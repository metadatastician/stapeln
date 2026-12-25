# SPDX-License-Identifier: MPL-2.0
defmodule Stapeln.Auth.FreeMemory do
  @moduledoc """
  How much memory this server can still use.

  Linux grants a request for memory it does not have, and ends a program when the
  memory is used. `Stapeln.Auth.Password` asks here first.
  """

  @doc """
  Free memory in KiB: the machine's, or the container's if that is less. `:unknown`
  on systems without `/proc/meminfo`.
  """
  @spec kib(Path.t(), Path.t()) :: non_neg_integer() | :unknown
  def kib(meminfo \\ "/proc/meminfo", cgroup \\ "/sys/fs/cgroup") do
    # Atoms sort after numbers, so :unknown loses to any number.
    min(machine(meminfo), container(cgroup))
  end

  defp machine(meminfo) do
    with {:ok, text} <- File.read(meminfo),
         [_, kib] <- Regex.run(~r/^MemAvailable:\s+(\d+) kB$/m, text) do
      String.to_integer(kib)
    else
      _ -> :unknown
    end
  end

  # Files read recently count as used, but are given up when memory is needed.
  defp container(cgroup) do
    with {:ok, limit} <- number(Path.join(cgroup, "memory.max")),
         {:ok, used} <- number(Path.join(cgroup, "memory.current")),
         {:ok, stat} <- File.read(Path.join(cgroup, "memory.stat")),
         [_, reclaimable] <- Regex.run(~r/^inactive_file (\d+)$/m, stat) do
      max(limit - used + String.to_integer(reclaimable), 0) |> div(1024)
    else
      _ -> :unknown
    end
  end

  defp number(path) do
    with {:ok, text} <- File.read(path),
         {number, "\n"} <- Integer.parse(text),
         do: {:ok, number}
  end
end
