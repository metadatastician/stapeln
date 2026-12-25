# SPDX-License-Identifier: MPL-2.0
defmodule Stapeln.DataDirTest do
  @moduledoc "Where data is saved by default, and what becomes of files left in /tmp."

  # Changes application configuration and restarts shared processes.
  use ExUnit.Case, async: false

  import Bitwise

  alias Stapeln.Auth.UserStore
  alias Stapeln.DataDir
  alias Stapeln.NativeBridge
  alias Stapeln.PipelineStore
  alias Stapeln.SettingsStore
  alias Stapeln.StackStore
  alias Stapeln.StoreFile
  alias Stapeln.VeriSimDB

  @moduletag :capture_log
  @moduletag :tmp_dir

  @stacks ~s({"next_id":2,"stacks":{"1":{"id":1,"name":"old","description":null,) <>
            ~s("services":[],"created_at":"2026-01-02T03:04:05Z",) <>
            ~s("updated_at":"2026-01-02T03:04:05Z"}}})

  @pipelines ~s({"next_id":2,"pipelines":{"1":{"id":1,"name":"old","description":null,) <>
               ~s("pipeline":{},"validation":null,"created_at":"","updated_at":""}}})

  @users ~s({"next_id":2,"users":{"user_1":{"id":"user_1","email":"old","password_hash":"h",) <>
           ~s("created_at":"2026-01-02T03:04:05Z"}}})

  # Exactly what the versions that used /tmp wrote, and how to read it back.
  defp left_behind do
    [
      {StackStore, "stacks.json", "stapeln-stack-store.json", @stacks,
       fn -> StackStore.get(1) end},
      {PipelineStore, "pipelines.json", "stapeln-pipeline-store.json", @pipelines,
       fn -> PipelineStore.get(1) end},
      {UserStore, "users.json", "stapeln-user-store.json", @users,
       fn -> UserStore.get_by_email("old") end},
      {SettingsStore, "settings.json", "stapeln-settings.json", ~s({"theme":"old"}),
       fn ->
         with {:ok, %{"theme" => theme}} <- SettingsStore.get() do
           if theme == "old", do: {:ok, theme}, else: {:error, :not_found}
         end
       end}
    ]
  end

  # An empty data directory that does not exist yet, and a stand-in for /tmp.
  setup %{tmp_dir: tmp_dir} do
    stores = [
      stack_store_file: StackStore,
      pipeline_store_file: PipelineStore,
      settings_store_file: SettingsStore
    ]

    before = Application.get_all_env(:stapeln)
    old = Path.join(tmp_dir, "old")
    new = Path.join([tmp_dir, "share", "stapeln"])
    File.mkdir!(old)
    Application.put_env(:stapeln, :data_dir, new)
    Application.put_env(:stapeln, :old_data_dir, old)
    Application.put_env(:stapeln, UserStore, [])
    for {key, _store} <- stores, do: Application.delete_env(:stapeln, key)

    on_exit(fn ->
      Application.put_all_env(stapeln: before)
      for store <- [UserStore | Keyword.values(stores)], do: restart(store)
    end)

    %{old: old, new: new}
  end

  defp restart(store) do
    :ok = Supervisor.terminate_child(Stapeln.Supervisor, store)
    {:ok, _pid} = Supervisor.restart_child(Stapeln.Supervisor, store)
    :ok
  end

  test "the default is a directory that is kept, not a temporary one", %{old: _old} do
    Application.delete_env(:stapeln, :data_dir)
    path = DataDir.path("stacks.json")

    assert Path.type(path) == :absolute
    assert Path.dirname(path) == to_string(:filename.basedir(:user_data, "stapeln"))
    refute String.starts_with?(path, System.tmp_dir!() <> "/")
  end

  test "new data goes to the data directory, open to its owner only", %{old: old, new: new} do
    restart(StackStore)
    {:ok, _} = StackStore.create(%{name: "new"})

    assert File.ls!(new) == ["stacks.json"]
    assert (File.stat!(new).mode &&& 0o777) == 0o700
    assert File.ls!(old) == []
  end

  test "every old store is moved in and keeps its data", %{old: old, new: new} do
    for {store, name, old_name, contents, read} <- left_behind() do
      File.write!(Path.join(old, old_name), contents)
      restart(store)

      assert {:ok, _} = read.()
      assert File.read!(Path.join(new, name)) == contents
      assert (File.stat!(Path.join(new, name)).mode &&& 0o777) == 0o600
      refute File.exists?(Path.join(old, old_name))

      restart(store)
      assert {:ok, _} = read.()
    end

    assert Enum.sort(File.ls!(new)) == ~w(pipelines.json settings.json stacks.json users.json)
  end

  test "a damaged old store is refused, left alone, and moved once repaired",
       %{old: old, new: new} do
    for {store, name, old_name, contents, read} <- left_behind() do
      old_path = Path.join(old, old_name)
      damaged = binary_part(contents, 0, byte_size(contents) - 2)
      File.write!(old_path, damaged)
      restart(store)

      assert {:error, :store_unreadable} == read.()
      assert File.read!(old_path) == damaged
      refute File.exists?(Path.join(new, name))

      File.write!(old_path, contents)
      assert {:ok, _} = read.()
      refute File.exists?(old_path)
    end
  end

  test "an old store is refused, not skipped, when it cannot be copied", %{old: old, new: new} do
    old_path = Path.join(old, "stapeln-stack-store.json")
    File.write!(old_path, @stacks)
    # A file where the data directory should go.
    File.mkdir_p!(Path.dirname(new))
    Application.put_env(:stapeln, :data_dir, Path.join(new, "deeper"))
    File.mkdir!(new)
    File.write!(Path.join(new, "deeper"), "")
    restart(StackStore)

    assert {:error, :store_unreadable} == StackStore.get(1)
    assert File.read!(old_path) == @stacks
  end

  test "an old store never replaces a new one", %{old: old, new: new} do
    restart(StackStore)
    {:ok, _} = StackStore.create(%{name: "new"})
    in_use = File.read!(Path.join(new, "stacks.json"))
    old_path = Path.join(old, "stapeln-stack-store.json")
    File.write!(old_path, @stacks)
    restart(StackStore)

    assert {:ok, %{name: "new"}} = StackStore.get(1)
    assert File.read!(Path.join(new, "stacks.json")) == in_use
    assert File.read!(old_path) == @stacks
  end

  test "an old store from another account is not trusted", %{old: old} do
    old_path = Path.join(old, "stapeln-user-store.json")
    File.write!(old_path, @users)

    # Only root can give a file away, so elsewhere there is nothing to test.
    if File.chown(old_path, 65_534) == :ok do
      restart(UserStore)
      assert {:error, :not_found} == UserStore.get_by_email("old")
      assert File.read!(old_path) == @users
    end
  end

  test "of several requests at once, one moves the file and none loses it", %{old: old, new: new} do
    old_path = Path.join(old, "file")
    new_path = Path.join(new, "file")
    File.write!(old_path, "contents")

    results =
      1..20
      |> Task.async_stream(fn _ -> StoreFile.move_in(new_path, old_path, & &1) end)
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(results, &(&1 == :moved)) == 1
    assert File.read!(new_path) == "contents"
    assert File.ls!(new) == ["file"]
  end

  test "files that no store owns are moved when the server starts", %{old: old, new: new} do
    File.write!(Path.join(old, "stapeln-audit.jsonl"), "{}\n")
    File.write!(Path.join(old, "stapeln-native-store.json"), ~s({"next_id":1,"stacks":[]}))
    # Everything is running already, so only the first part of start/2 has an effect.
    assert {:error, {:already_started, _pid}} = Stapeln.Application.start(:normal, [])

    assert File.ls!(old) == []
    assert Enum.sort(File.ls!(new)) == ~w(audit.jsonl native-stacks.json)
  end

  test "the audit log is moved in and continued", %{old: old, new: new} do
    Application.delete_env(:stapeln, :verisimdb_audit_log)
    line = ~s({"id":"a","event_type":"validation","timestamp":"2026-01-01"})
    File.write!(Path.join(old, "stapeln-audit.jsonl"), line <> "\n")
    :ok = VeriSimDB.record(:validation, %{})

    assert [^line, _new] =
             new |> Path.join("audit.jsonl") |> File.read!() |> String.split("\n", trim: true)

    assert File.ls!(old) == []
  end

  describe "the native program" do
    setup %{tmp_dir: tmp_dir} do
      program = Path.join(tmp_dir, "bridge")
      # Answers with the name of the store file it was given.
      File.write!(program, """
      #!/bin/sh
      printf '{"error":"invalid_payload"}'
      printf '%s' "$STAPELN_NATIVE_STORE" > '#{program}.store'
      """)

      File.chmod!(program, 0o755)
      previous = Map.take(System.get_env(), ~w(STAPELN_NATIVE_FFI_BIN STAPELN_NATIVE_STORE))
      System.put_env("STAPELN_NATIVE_FFI_BIN", program)
      System.delete_env("STAPELN_NATIVE_STORE")

      on_exit(fn ->
        System.delete_env("STAPELN_NATIVE_FFI_BIN")
        System.delete_env("STAPELN_NATIVE_STORE")
        System.put_env(previous)
      end)

      %{given: program <> ".store"}
    end

    test "is told to use the data directory, and its old store is moved there",
         %{old: old, new: new, given: given} do
      contents = ~s({"next_id":1,"stacks":[]})
      File.write!(Path.join(old, "stapeln-native-store.json"), contents)
      NativeBridge.list_stacks()

      path = Path.join(new, "native-stacks.json")
      assert File.read!(given) == path
      assert File.read!(path) == contents
      assert File.ls!(old) == []
    end

    test "is not started while its old store is damaged", %{old: old, given: given} do
      File.write!(Path.join(old, "stapeln-native-store.json"), "damaged")

      assert {:error, :store_unreadable} == NativeBridge.list_stacks()
      refute File.exists?(given)
    end

    test "keeps the store it was configured with", %{given: given, tmp_dir: tmp_dir} do
      chosen = Path.join(tmp_dir, "chosen.json")
      System.put_env("STAPELN_NATIVE_STORE", chosen)
      NativeBridge.list_stacks()
      assert File.read!(given) == chosen
    end
  end
end
