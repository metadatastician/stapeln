# SPDX-License-Identifier: MPL-2.0
defmodule Stapeln.NativeBridgeTest do
  # Sets an environment variable, which every process shares.
  use StapelnWeb.ConnCase, async: false

  alias Stapeln.NativeBridge
  alias Stapeln.Stacks
  alias Stapeln.StackStore

  @moduletag :capture_log

  @stack ~s({"id":7,"name":"shop","description":null,) <>
           ~s("services":[{"name":"api","kind":"web","port":3000},) <>
           ~s({"name":"job","kind":"worker","port":null,"depends_on":["api"]}],) <>
           ~s("design":{"canvas":{"zoom":2}},) <>
           ~s("created_at":"1798184261","updated_at":"1798184262"})

  @decoded %{
    id: 7,
    name: "shop",
    description: nil,
    services: [
      %{name: "api", kind: "web", port: 3000},
      %{name: "job", kind: "worker", depends_on: ["api"]}
    ],
    design: %{"canvas" => %{"zoom" => 2}},
    created_at: ~U[2026-12-25 07:37:41Z],
    updated_at: ~U[2026-12-25 07:37:42Z]
  }

  setup do
    previous = System.get_env("STAPELN_NATIVE_FFI_BIN")

    on_exit(fn ->
      if previous,
        do: System.put_env("STAPELN_NATIVE_FFI_BIN", previous),
        else: System.delete_env("STAPELN_NATIVE_FFI_BIN")
    end)
  end

  # Stand-ins for ffi/zig's stapeln_bridge, so these tests need no Zig.

  defp with_native_script(script) do
    path = temporary_path("bridge")
    File.write!(path, "#!/bin/sh\n#{script}\n")
    File.chmod!(path, 0o755)
    System.put_env("STAPELN_NATIVE_FFI_BIN", path)
  end

  defp with_native_reply(reply), do: with_native_script("printf '%s' '#{reply}'")

  # Notes each create in a file and returns a function that counts them.
  defp with_counting_store(reply) do
    log = temporary_path("saved")

    with_native_script("""
    if [ "$1" = create_stack ]; then echo saved >> '#{log}'; fi
    printf '%s' '#{reply}'
    """)

    fn -> if File.exists?(log), do: log |> File.stream!() |> Enum.count(), else: 0 end
  end

  defp temporary_path(label) do
    path =
      Path.join(System.tmp_dir!(), "stapeln-#{label}-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm(path) end)
    path
  end

  # What a client does when a create goes wrong: try once more.
  defp create_with_retry(attrs) do
    with {:error, _reason} <- create(attrs), do: create(attrs)
  end

  defp create(attrs) do
    Stacks.create(attrs)
  rescue
    error -> {:error, error}
  end

  describe "replies" do
    test "a created stack comes back in the shape every caller reads" do
      with_native_reply(~s({"ok":#{@stack}}))
      assert {:ok, @decoded} == Stacks.create(%{name: "shop"})
    end

    test "fetch, update and list return the same shape" do
      with_native_reply(~s({"ok":#{@stack}}))
      assert {:ok, @decoded} == Stacks.fetch(7)
      assert {:ok, @decoded} == Stacks.update(7, %{name: "shop"})

      with_native_reply(~s({"ok":[#{@stack}]}))
      assert {:ok, [@decoded]} == Stacks.list()
    end

    test "a validation report comes back in the shape every caller reads" do
      finding = ~s({"id":"services.empty","severity":"high","message":"m","hint":"h"})
      with_native_reply(~s({"ok":{"score":80,"findings":[#{finding}],"stack":#{@stack}}}))

      assert {:ok, report} = Stacks.validate(7)
      assert report.score == 80

      assert report.findings == [
               %{id: "services.empty", severity: :high, message: "m", hint: "h"}
             ]

      assert report.stack == @decoded
    end

    test "scans read the stack from the program's store" do
      with_native_reply(~s({"ok":#{@stack}}))
      assert {:ok, %{grade: _}} = Stacks.security_scan(7)
      assert {:ok, %{gaps: _}} = Stacks.gap_analysis(7)
    end
  end

  describe "a stack is saved once, in one store" do
    test "a client that retries a failed create does not save the stack twice" do
      saved = with_counting_store(~s({"ok":#{@stack}}))

      assert {:ok, %{id: 7}} = create_with_retry(%{name: "shop"})
      assert saved.() == 1
    end

    test "a reply that cannot be read does not cause a second save elsewhere" do
      saved = with_counting_store("not json")
      before = StackStore.list()

      assert {:error, :native_protocol_error} == Stacks.create(%{name: "shop"})
      assert saved.() == 1
      assert StackStore.list() == before
    end

    for {reply, expected} <- [
          {"store_unreadable", :store_unreadable},
          {"store_write_failed", :store_write_failed},
          {"store_full", :store_full},
          {"something_new", :native_protocol_error},
          {"not_found", :not_found},
          {"invalid_payload", "invalid stack data"}
        ] do
      test "the error #{reply} reaches the caller and nothing is saved elsewhere" do
        with_native_reply(~s({"error":"#{unquote(reply)}"}))
        before = StackStore.list()

        assert {:error, unquote(expected)} == NativeBridge.create_stack(%{name: "no"})
        assert StackStore.list() == before
      end
    end

    test "a program that fails or cannot start is an error, not another store" do
      before = StackStore.list()

      with_native_script("exit 3")
      assert {:error, :native_unavailable} == Stacks.create(%{name: "shop"})

      System.put_env("STAPELN_NATIVE_FFI_BIN", "/nonexistent/stapeln_bridge")
      assert {:error, :native_unavailable} == Stacks.create(%{name: "shop"})
      assert {:error, :native_unavailable} == Stacks.list()

      assert StackStore.list() == before
    end
  end

  describe "what clients see" do
    test "REST creates a stack through the program", %{conn: conn} do
      with_native_reply(~s({"ok":#{@stack}}))
      conn = post(conn, ~p"/api/stacks", %{"name" => "shop"})
      assert %{"data" => %{"id" => 7}} = json_response(conn, 201)
    end

    test "REST answers 503 when the store fails", %{conn: conn} do
      with_native_reply(~s({"error":"store_unreadable"}))

      assert %{"error" => _} = conn |> get(~p"/api/stacks") |> json_response(503)

      assert %{"error" => _} =
               conn |> post(~p"/api/stacks", %{"name" => "shop"}) |> json_response(503)

      assert %{"error" => _} = conn |> get(~p"/api/stacks/7") |> json_response(503)
    end
  end
end
