# SPDX-License-Identifier: MPL-2.0
defmodule Stapeln.NativeBridgeTest do
  # Sets an environment variable, which every process shares.
  use ExUnit.Case, async: false

  alias Stapeln.NativeBridge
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
end
