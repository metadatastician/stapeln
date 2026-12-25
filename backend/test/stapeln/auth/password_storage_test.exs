# SPDX-License-Identifier: MPL-2.0
defmodule Stapeln.Auth.PasswordStorageTest do
  @moduledoc "What is stored for an account, how old records are replaced, and what is logged."

  # Changes application configuration, the log level and shared processes.
  use StapelnWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias Stapeln.Auth
  alias Stapeln.Auth.Password
  alias Stapeln.Auth.UserStore
  alias Stapeln.FakeVeriSimDB

  @moduletag :tmp_dir

  @password "correct horse battery"
  @email "someone@example.com"

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "users.json")
    start_store(path)

    on_exit(fn ->
      start_store(nil)
      System.delete_env("VERISIMDB_URL")
    end)

    %{path: path}
  end

  defp start_store(path) do
    Application.put_env(:stapeln, UserStore, persist_path: path)
    Supervisor.terminate_child(Stapeln.Supervisor, UserStore)
    {:ok, _pid} = Supervisor.restart_child(Stapeln.Supervisor, UserStore)
  end

  defp sha256(password), do: :crypto.hash(:sha256, password) |> Base.encode16(case: :lower)

  # The file exactly as the version before Argon2id wrote it.
  defp write_old_account(path) do
    File.write!(path, """
    {"next_id":2,"users":{"user_1":{"id":"user_1","email":"#{@email}",\
    "password_hash":"#{sha256(@password)}","created_at":"2026-01-02T03:04:05Z"}}}\
    """)
  end

  defp record(path) do
    path |> File.read!() |> Jason.decode!() |> get_in(["users", "user_1", "password_hash"])
  end

  test "an account is stored with an Argon2id record", %{path: path} do
    {:ok, _token} = Auth.register(@email, @password)

    assert "$argon2id$v=19$" <> _ = record(path)
    refute File.read!(path) =~ @password
    refute File.read!(path) =~ sha256(@password)
  end

  test "two accounts with one password have different records", %{path: path} do
    {:ok, _} = Auth.register("a@example.com", @password)
    {:ok, _} = Auth.register("b@example.com", @password)

    users = path |> File.read!() |> Jason.decode!() |> Map.fetch!("users") |> Map.values()
    assert users |> Enum.uniq_by(& &1["password_hash"]) |> length() == 2
  end

  describe "an old record" do
    setup %{path: path}, do: write_old_account(path)

    test "is replaced at the next successful login, and nothing of it is kept",
         %{path: path, tmp_dir: dir} do
      assert {:ok, _} = Auth.login(@email, @password)
      assert "$argon2id$" <> _ = record(path)
      assert File.ls!(dir) == ["users.json"]
      refute File.read!(path) =~ sha256(@password)

      assert {:ok, _} = Auth.login(@email, @password)
      assert {:error, :invalid_credentials} == Auth.login(@email, "wrong")
      # The rest of the account is as it was.
      assert {:ok, %{id: "user_1", created_at: "2026-01-02T03:04:05Z"}} =
               UserStore.get_by_email(@email)
    end

    test "is not replaced by a failed login", %{path: path} do
      assert {:error, :invalid_credentials} == Auth.login(@email, "wrong")
      assert record(path) == sha256(@password)
    end

    @tag :capture_log
    test "does not lock the account out if it cannot be replaced", %{tmp_dir: dir} do
      # The name is legal, but leaves no room for the temporary file's.
      path = Path.join(dir, String.duplicate("u", 250))
      write_old_account(path)
      start_store(path)

      for _ <- 1..2, do: assert({:ok, _} = Auth.login(@email, @password))
      assert record(path) == sha256(@password)
    end

    test "is not replaced if the account changed in the meantime", %{path: path} do
      :ok = UserStore.replace_password_hash("user_1", sha256(@password), "changed")

      assert {:error, :changed} ==
               UserStore.replace_password_hash("user_1", sha256(@password), "late")

      assert record(path) == "changed"
    end
  end

  test "a record made with weaker parameters is replaced too", %{path: path} do
    {:ok, _} = Auth.register(@email, @password)
    weaker = record(path)
    before = Application.get_env(:stapeln, Password)
    on_exit(fn -> Application.put_env(:stapeln, Password, before) end)
    Application.put_env(:stapeln, Password, m_cost: before[:m_cost] + 1)

    assert {:ok, _} = Auth.login(@email, @password)
    assert record(path) != weaker
    replaced = record(path)
    assert {:ok, _} = Auth.login(@email, @password)
    assert record(path) == replaced
  end

  @tag :capture_log
  test "clients are told to try again when no password can be checked", %{conn: conn} do
    before = Application.get_env(:stapeln, Password)
    on_exit(fn -> Application.put_env(:stapeln, Password, before) end)
    Application.put_env(:stapeln, Password, m_cost: 34)
    account = %{"email" => @email, "password" => @password}

    assert conn |> post(~p"/api/auth/register", account) |> json_response(503)
    assert conn |> post(~p"/api/auth/login", account) |> json_response(503)
  end

  describe "with VeriSimDB" do
    setup do
      octad = %{
        "id" => "7",
        "metadata" => %{
          "collection" => "users",
          "email" => @email,
          "password_hash" => sha256(@password),
          "other" => 1
        }
      }

      start_supervised!(%{
        id: Agent,
        start: {Agent, :start_link, [fn -> octad end, [name: FakeVeriSimDB]]}
      })

      server = start_supervised!({Bandit, plug: FakeVeriSimDB, port: 0, startup_log: false})
      {:ok, {_address, port}} = ThousandIsland.listener_info(server)
      System.put_env("VERISIMDB_URL", "http://127.0.0.1:#{port}")
      :ok
    end

    test "an old record is replaced and the rest of the account is kept" do
      assert {:ok, _} = Auth.login(@email, @password)

      assert %{"metadata" => metadata, "title" => @email} = Agent.get(FakeVeriSimDB, & &1)
      assert {"$argon2id$" <> _, rest} = Map.pop!(metadata, "password_hash")
      assert rest == %{"collection" => "users", "email" => @email, "other" => 1}

      assert {:ok, _} = Auth.login(@email, @password)
      assert {:error, :invalid_credentials} == Auth.login(@email, "wrong")
    end

    test "a broken reply is logged without its contents" do
      Agent.update(FakeVeriSimDB, fn _ -> ~s([{"password_hash":"#{sha256(@password)}") end)
      log = capture_log(fn -> assert {:error, :db_error} == Auth.login(@email, @password) end)

      assert log =~ "get_user_by_email failed"
      refute log =~ sha256(@password)
    end
  end

  describe "the log, at its most detailed," do
    setup do
      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)
    end

    # Everything about the password that must never be written down.
    defp assert_no_secrets(log, path) do
      for secret <- [
            @password,
            sha256(@password),
            "$argon2",
            "wrong horse",
            sha256("wrong horse")
          ] do
        refute log =~ secret
      end

      if File.exists?(path), do: refute(log =~ record(path))
    end

    test "has no password or record after registering and logging in", %{conn: conn, path: path} do
      log =
        capture_log(fn ->
          account = %{"email" => @email, "password" => @password}
          wrong = %{account | "password" => "wrong horse"}
          assert conn |> post(~p"/api/auth/register", account) |> response(201)
          assert conn |> post(~p"/api/auth/register", account) |> response(409)
          assert conn |> post(~p"/api/auth/login", account) |> response(200)
          assert conn |> post(~p"/api/auth/login", wrong) |> response(401)
          assert conn |> post(~p"/api/auth/login", %{wrong | "email" => "no"}) |> response(401)
        end)

      # The requests were logged, so this is not an empty log.
      assert log =~ "[FILTERED]"
      assert_no_secrets(log, path)
    end

    test "has none after replacing an old record, or failing to", %{path: path, tmp_dir: dir} do
      log =
        capture_log(fn ->
          write_old_account(path)
          {:ok, _} = Auth.login(@email, @password)

          other = Path.join(dir, String.duplicate("u", 250))
          write_old_account(other)
          start_store(other)
          {:ok, _} = Auth.login(@email, @password)
        end)

      assert log =~ "brought up to date"
      assert log =~ "could not be replaced"
      assert_no_secrets(log, path)
    end

    test "has none when a request has the wrong shape", %{conn: conn, path: path} do
      log =
        capture_log(fn ->
          for route <- [~p"/api/auth/register", ~p"/api/auth/login"] do
            account = %{"email" => [@email], "password" => @password}
            assert conn |> post(route, account) |> json_response(400)
          end
        end)

      assert_no_secrets(log, path)
    end

    test "has none when the account store crashes", %{path: path} do
      {:ok, _} = Auth.register(@email, @password)

      log =
        capture_log(fn ->
          # No such request, with the record in it: the worst case.
          caller =
            Task.Supervisor.async_nolink(Stapeln.TaskSupervisor, fn ->
              GenServer.call(UserStore, {:no_such_request, fn -> record(path) end})
            end)

          assert {:exit, _} = Task.yield(caller) || Task.shutdown(caller)
          # The supervisor starts it again.
          wait_for_store()
        end)

      assert log =~ "the account store failed"
      assert_no_secrets(log, path)
      assert {:ok, _} = Auth.login(@email, @password)
    end

    defp wait_for_store do
      if Process.whereis(UserStore) == nil do
        Process.sleep(10)
        wait_for_store()
      end
    end
  end

  test "a look at the running account store shows no records" do
    {:ok, _} = Auth.register(@email, @password)

    refute inspect(:sys.get_status(UserStore), limit: :infinity, printable_limit: :infinity) =~
             "$argon2"
  end
end
