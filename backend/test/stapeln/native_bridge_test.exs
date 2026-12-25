# SPDX-License-Identifier: MPL-2.0
defmodule Stapeln.NativeBridgeTest do
  # Sets an environment variable, which every process shares.
  use ExUnit.Case, async: false

  alias Stapeln.NativeBridge
  alias Stapeln.Stacks
  alias Stapeln.StackStore

  # A stand-in for ffi/zig's stapeln_bridge that always gives one answer.
  defp with_native_reply(reply) do
    path = Path.join(System.tmp_dir!(), "stapeln-bridge-#{System.unique_integer([:positive])}")
    File.write!(path, "#!/bin/sh\nprintf '%s' '#{reply}'\n")
    File.chmod!(path, 0o755)
    previous = System.get_env("STAPELN_NATIVE_FFI_BIN")
    System.put_env("STAPELN_NATIVE_FFI_BIN", path)

    on_exit(fn ->
      if previous,
        do: System.put_env("STAPELN_NATIVE_FFI_BIN", previous),
        else: System.delete_env("STAPELN_NATIVE_FFI_BIN")

      File.rm(path)
    end)
  end

  for reason <- ["store_unreadable", "store_write_failed"] do
    test "#{reason} reaches the caller and nothing is saved elsewhere" do
      with_native_reply(~s({"error":"#{unquote(reason)}"}))
      before = StackStore.list()

      assert {:error, unquote(reason)} = NativeBridge.create_stack(%{name: "must not be saved"})
      assert StackStore.list() == before
    end
  end

  @stack ~s({"id":7,"name":"shop","description":null,) <>
           ~s("services":[{"name":"api","kind":"web","port":3000},{"name":"job","kind":"worker","port":null}],) <>
           ~s("created_at":"1798184261","updated_at":"1798184262"})

  @decoded %{
    id: 7,
    name: "shop",
    description: nil,
    services: [%{name: "api", kind: "web", port: 3000}, %{name: "job", kind: "worker"}],
    design: nil,
    created_at: ~U[2026-12-25 07:37:41Z],
    updated_at: ~U[2026-12-25 07:37:42Z]
  }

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
    assert report.findings == [%{id: "services.empty", severity: :high, message: "m", hint: "h"}]
    assert report.stack == @decoded
  end
end
