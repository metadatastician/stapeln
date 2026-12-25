# SPDX-License-Identifier: MPL-2.0
defmodule Stapeln.StorePersistenceTest do
  @moduledoc """
  What must be true of every store that saves to a file. Each test runs against
  the real, supervised stores with a file in a temporary directory.
  """

  # Changes application configuration and restarts shared processes.
  use StapelnWeb.ConnCase, async: false

  alias Stapeln.Auth
  alias Stapeln.Auth.UserStore
  alias Stapeln.PipelineStore
  alias Stapeln.SettingsStore
  alias Stapeln.StackStore

  @moduletag :capture_log
  @moduletag :tmp_dir

  @stores [StackStore, PipelineStore, UserStore, SettingsStore]

  # Restores every store to memory only, as config/test.exs has it.
  setup do
    on_exit(fn ->
      for store <- @stores do
        configure(store, nil)
        restart(store)
      end
    end)
  end

  defp configure(StackStore, path), do: Application.put_env(:stapeln, :stack_store_file, path)

  defp configure(PipelineStore, path),
    do: Application.put_env(:stapeln, :pipeline_store_file, path)

  defp configure(SettingsStore, path),
    do: Application.put_env(:stapeln, :settings_store_file, path)

  defp configure(UserStore, path),
    do: Application.put_env(:stapeln, UserStore, persist_path: path)

  defp restart(store) do
    :ok = Supervisor.terminate_child(Stapeln.Supervisor, store)
    {:ok, _pid} = Supervisor.restart_child(Stapeln.Supervisor, store)
    :ok
  end

  defp start(store, path) do
    configure(store, path)
    restart(store)
  end

  # Saves something called `name`; `saved` reads it back.

  defp save(StackStore, name),
    do: StackStore.create(%{name: name, services: [%{name: "api", kind: "web", port: 80}]})

  defp save(PipelineStore, name),
    do: PipelineStore.create(%{name: name, pipeline: %{"nodes" => []}})

  defp save(UserStore, name), do: UserStore.create(name, "hash of #{name}")
  defp save(SettingsStore, name), do: SettingsStore.update(%{name => true})

  defp saved(StackStore, name), do: find(StackStore.list(), name)
  defp saved(PipelineStore, name), do: find(PipelineStore.list(), name)
  defp saved(UserStore, name), do: UserStore.get_by_email(name)

  defp saved(SettingsStore, name) do
    with {:ok, settings} <- SettingsStore.get(), do: Map.fetch(settings, name)
  end

  defp find({:ok, items}, name) do
    case Enum.find(items, &(&1.name == name)) do
      nil -> {:error, :not_found}
      item -> {:ok, item}
    end
  end

  defp find(error, _name), do: error

  for store <- @stores do
    describe "#{inspect(store)}" do
      @describetag store: store

      test "keeps its data over a restart", %{store: store, tmp_dir: dir} do
        path = Path.join(dir, "store.json")
        start(store, path)
        {:ok, _} = save(store, "first")
        {:ok, before} = saved(store, "first")

        restart(store)
        assert {:ok, before} == saved(store, "first")
      end

      test "refuses a damaged file, leaves it alone, and recovers once repaired",
           %{store: store, tmp_dir: dir} do
        path = Path.join(dir, "store.json")
        start(store, path)
        {:ok, _} = save(store, "first")
        good = File.read!(path)

        for damaged <- ["not json", "", "[]", binary_part(good, 0, div(byte_size(good), 2))] do
          File.write!(path, damaged)
          restart(store)

          assert {:error, :store_unreadable} == saved(store, "first")
          assert {:error, :store_unreadable} == save(store, "second")
          assert File.read!(path) == damaged

          File.write!(path, good)
          assert {:ok, _} = saved(store, "first")
        end
      end

      test "refuses a file damaged while it runs", %{store: store, tmp_dir: dir} do
        path = Path.join(dir, "store.json")
        start(store, path)
        {:ok, _} = save(store, "first")

        File.write!(path, "damaged since")
        assert {:error, :store_unreadable} == save(store, "second")
        assert File.read!(path) == "damaged since"
      end

      test "refuses a file it cannot open", %{store: store, tmp_dir: dir} do
        # A link to itself cannot be opened by any user, root included.
        path = Path.join(dir, "store.json")
        File.ln_s!("store.json", path)
        start(store, path)

        assert {:error, :store_unreadable} == save(store, "first")
        assert {:ok, "store.json"} == File.read_link(path)
      end

      test "reports a failed save and does not keep the change", %{store: store, tmp_dir: dir} do
        # The name is legal, but leaves no room for the temporary file's.
        path = Path.join(dir, String.duplicate("s", 250))
        start(store, path)

        assert {:error, :store_write_failed} == save(store, "first")
        refute match?({:ok, _}, saved(store, "first"))
        refute File.exists?(path)
      end

      test "does not report success when there is nowhere to save", %{store: store, tmp_dir: dir} do
        blocker = Path.join(dir, "a-file")
        File.write!(blocker, "")
        start(store, Path.join(blocker, "store.json"))

        assert {:error, _reason} = save(store, "first")
      end

      test "does not overwrite a change made by something else", %{store: store, tmp_dir: dir} do
        path = Path.join(dir, "store.json")
        start(store, path)
        {:ok, _} = save(store, "first")
        only_first = File.read!(path)
        {:ok, _} = save(store, "theirs")
        with_theirs = File.read!(path)

        # Back to a server that has only seen the first save...
        File.write!(path, only_first)
        restart(store)
        # ...when another program puts its own version in place.
        File.write!(path <> ".other", with_theirs)
        File.rename!(path <> ".other", path)

        {:ok, _} = save(store, "ours")
        for name <- ["first", "theirs", "ours"], do: assert({:ok, _} = saved(store, name))
      end

      test "writes the data back if the file is removed while it runs",
           %{store: store, tmp_dir: dir} do
        path = Path.join(dir, "store.json")
        start(store, path)
        {:ok, _} = save(store, "first")
        File.rm!(path)
        {:ok, _} = save(store, "second")

        restart(store)
        for name <- ["first", "second"], do: assert({:ok, _} = saved(store, name))
      end

      test "saves by renaming, readable by the owner only", %{store: store, tmp_dir: dir} do
        path = Path.join(dir, "store.json")
        start(store, path)
        {:ok, _} = save(store, "first")
        before = File.stat!(path)
        {:ok, _} = save(store, "second")

        assert File.stat!(path).inode != before.inode
        assert Bitwise.band(before.mode, 0o777) == 0o600
        assert File.ls!(dir) == ["store.json"]
      end

      test "saves to the file a link points to", %{store: store, tmp_dir: dir} do
        path = Path.join(dir, "store.json")
        File.mkdir!(Path.join(dir, "elsewhere"))
        File.ln_s!("elsewhere/real.json", path)
        start(store, path)
        for name <- ["first", "second"], do: {:ok, _} = save(store, name)

        assert {:ok, "elsewhere/real.json"} == File.read_link(path)
        assert {:ok, %{type: :regular}} = File.lstat(Path.join(dir, "elsewhere/real.json"))
      end
    end
  end

  describe "contents that would lose data if saved again" do
    test "a field from a newer version is refused", %{tmp_dir: dir} do
      path = Path.join(dir, "store.json")

      for {store, contents} <- [
            {StackStore, ~s({"next_id":1,"stacks":{},"later":1})},
            {PipelineStore, ~s({"next_id":1,"pipelines":{},"later":1})},
            {UserStore, ~s({"next_id":1,"users":{},"later":1})}
          ] do
        File.write!(path, contents)
        start(store, path)
        assert {:error, :store_unreadable} == save(store, "first")
        assert File.read!(path) == contents
      end

      # Settings are a plain map, so an unknown one is simply kept.
      File.write!(path, ~s({"later":1}))
      start(SettingsStore, path)
      {:ok, _} = save(SettingsStore, "first")
      assert %{"later" => 1, "first" => true} = path |> File.read!() |> Jason.decode!()
    end

    test "a next id that is already taken does not replace the stack that has it",
         %{tmp_dir: dir} do
      path = Path.join(dir, "store.json")
      start(StackStore, path)
      {:ok, %{id: 1}} = save(StackStore, "first")
      File.write!(path, path |> File.read!() |> String.replace(~s("next_id":2), ~s("next_id":1)))
      restart(StackStore)

      assert {:ok, %{id: 2}} = save(StackStore, "second")
      assert {:ok, %{id: 1}} = saved(StackStore, "first")
    end
  end

  describe "what clients see when a store is damaged" do
    setup %{tmp_dir: dir} do
      path = Path.join(dir, "damaged.json")
      File.write!(path, "damaged")
      for store <- @stores, do: start(store, path)
      :ok
    end

    test "a correct password is not reported as wrong", %{conn: conn} do
      assert {:error, :store_unreadable} == Auth.login("someone@example.com", "password")

      account = %{"email" => "someone@example.com", "password" => "password"}
      assert conn |> post(~p"/api/auth/login", account) |> json_response(503)
      assert conn |> post(~p"/api/auth/register", account) |> json_response(503)
    end

    test "every saved resource answers 503", %{conn: conn} do
      pipeline = %{
        "nodes" => [%{"id" => "a", "type" => "source", "config" => %{"image" => "a:1"}}]
      }

      assert conn |> get(~p"/api/stacks") |> json_response(503)
      assert conn |> post(~p"/api/stacks", %{"name" => "x"}) |> json_response(503)
      assert conn |> get(~p"/api/settings") |> json_response(503)
      assert conn |> put(~p"/api/settings", %{"theme" => "light"}) |> json_response(503)
      assert conn |> get(~p"/api/pipelines/1") |> json_response(503)
      assert conn |> delete(~p"/api/pipelines/1") |> json_response(503)
      assert conn |> put(~p"/api/pipelines/1", %{"pipeline" => pipeline}) |> json_response(503)
    end
  end
end
