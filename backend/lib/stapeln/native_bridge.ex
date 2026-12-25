# SPDX-License-Identifier: MPL-2.0
defmodule Stapeln.NativeBridge do
  @moduledoc """
  Single API boundary for ABI/FFI interaction.

  Contract source of truth:
  - Idris2 ABI definitions: `src/abi/Types.idr`, `src/abi/Foreign.idr`
  - Zig FFI implementation: `ffi/zig/src/main.zig`

  If `STAPELN_NATIVE_FFI_BIN` points to an executable, this module calls it.
  Otherwise it tries `Stapeln.DbStore` (VeriSimDB), and finally falls back
  to in-memory GenServer stores.
  """

  alias Stapeln.DbStore
  alias Stapeln.StackStore
  alias Stapeln.ValidationEngine
  alias Stapeln.SecurityScanner
  alias Stapeln.GapAnalyzer
  alias Stapeln.BuildSimulator
  alias Stapeln.WhatIfEngine
  alias Stapeln.SupplyChainAnalyzer

  @type op ::
          :list_stacks | :create_stack | :get_stack | :update_stack | :validate_stack
          | :security_scan | :gap_analysis | :build_simulate | :what_if | :supply_chain

  @spec backend() :: :zig_cli | :elixir
  def backend do
    case native_bin() do
      nil -> :elixir
      _ -> :zig_cli
    end
  end

  @spec list_stacks() :: {:ok, [map()]}
  def list_stacks do
    dispatch(:list_stacks, %{})
  end

  @spec create_stack(map()) :: {:ok, map()} | {:error, term()}
  def create_stack(attrs) when is_map(attrs) do
    dispatch(:create_stack, attrs)
  end

  @spec get_stack(pos_integer()) :: {:ok, map()} | {:error, :not_found}
  def get_stack(id) when is_integer(id) and id > 0 do
    dispatch(:get_stack, %{id: id})
  end

  @spec update_stack(pos_integer(), map()) :: {:ok, map()} | {:error, :not_found}
  def update_stack(id, attrs) when is_integer(id) and id > 0 and is_map(attrs) do
    dispatch(:update_stack, %{id: id, attrs: attrs})
  end

  @spec validate_stack(pos_integer()) :: {:ok, map()} | {:error, :not_found}
  def validate_stack(id) when is_integer(id) and id > 0 do
    dispatch(:validate_stack, %{id: id})
  end

  @spec security_scan(pos_integer()) :: {:ok, map()} | {:error, :not_found}
  def security_scan(id) when is_integer(id) and id > 0 do
    dispatch(:security_scan, %{id: id})
  end

  @spec gap_analysis(pos_integer()) :: {:ok, map()} | {:error, :not_found}
  def gap_analysis(id) when is_integer(id) and id > 0 do
    dispatch(:gap_analysis, %{id: id})
  end

  @doc "Simulate a container build from a pipeline graph (no real containers)."
  @spec build_simulate(map()) :: {:ok, map()}
  def build_simulate(pipeline) when is_map(pipeline) do
    {:ok, BuildSimulator.simulate(pipeline)}
  end

  @doc "Compare pipeline variants for what-if analysis."
  @spec what_if(map(), [map()]) :: {:ok, map()}
  def what_if(pipeline, scenarios) when is_map(pipeline) and is_list(scenarios) do
    {:ok, WhatIfEngine.compare(pipeline, scenarios)}
  end

  @doc "Analyze supply chain integrity of a pipeline."
  @spec supply_chain_analyze(map()) :: {:ok, map()}
  def supply_chain_analyze(pipeline) when is_map(pipeline) do
    {:ok, SupplyChainAnalyzer.analyze(pipeline)}
  end

  # The binary could not read or save its own store. Falling back would write the
  # stack somewhere else and report success, so the caller gets the error.
  @store_errors ["store_unreadable", "store_write_failed"]

  defp dispatch(op, payload) do
    case call_native(op, payload) do
      {:ok, _value} = ok -> ok
      {:error, reason} when reason in @store_errors -> {:error, reason}
      _ -> call_fallback(op, payload)
    end
  end

  defp call_native(op, payload) do
    with bin when is_binary(bin) <- native_bin(),
         input <- Jason.encode!(payload),
         {output, 0} <- System.cmd(bin, [Atom.to_string(op), input], stderr_to_stdout: true),
         {:ok, decoded} <- Jason.decode(output) do
      decode_native(op, decoded)
    else
      _ -> {:error, :native_unavailable}
    end
  end

  defp decode_native(:list_stacks, %{"ok" => stacks}) when is_list(stacks),
    do: {:ok, Enum.map(stacks, &decode_stack/1)}

  defp decode_native(:validate_stack, %{"ok" => %{"stack" => stack} = report}) do
    {:ok,
     %{
       score: report["score"],
       findings: Enum.map(report["findings"], &decode_finding/1),
       stack: decode_stack(stack)
     }}
  end

  defp decode_native(op, %{"ok" => stack})
       when op in [:create_stack, :get_stack, :update_stack] and is_map(stack),
       do: {:ok, decode_stack(stack)}

  defp decode_native(_op, %{"error" => reason}) when is_binary(reason), do: {:error, reason}
  defp decode_native(_op, _reply), do: {:error, :native_protocol_error}

  # The binary replies in JSON. Callers expect the same shape StackStore returns:
  # atom keys, and DateTime timestamps.
  defp decode_stack(stack) do
    %{
      id: stack["id"],
      name: stack["name"],
      description: stack["description"],
      services: Enum.map(stack["services"] || [], &decode_service/1),
      design: stack["design"],
      created_at: decode_time(stack["created_at"]),
      updated_at: decode_time(stack["updated_at"])
    }
  end

  defp decode_service(service) do
    for key <- [:name, :kind, :port], value = service[Atom.to_string(key)], into: %{} do
      {key, value}
    end
  end

  # ValidationEngine reports severity as an atom, and so must this.
  defp decode_finding(finding) do
    %{
      id: finding["id"],
      severity: decode_severity(finding["severity"]),
      message: finding["message"],
      hint: finding["hint"]
    }
  end

  defp decode_severity("low"), do: :low
  defp decode_severity("medium"), do: :medium
  defp decode_severity("high"), do: :high
  defp decode_severity("critical"), do: :critical

  # The binary writes Unix seconds as a string.
  defp decode_time(value) do
    value |> String.to_integer() |> DateTime.from_unix!()
  end

  defp native_bin do
    case System.get_env("STAPELN_NATIVE_FFI_BIN") do
      nil ->
        nil

      path ->
        System.find_executable(path)
    end
  end

  defp call_fallback(:list_stacks, _payload) do
    if DbStore.available?() do
      DbStore.list_stacks()
    else
      {:ok, StackStore.list()}
    end
  end

  defp call_fallback(:create_stack, attrs) do
    if DbStore.available?() do
      DbStore.create_stack(attrs)
    else
      StackStore.create(attrs)
    end
  end

  defp call_fallback(:get_stack, %{id: id}) do
    if DbStore.available?() do
      DbStore.get_stack(id)
    else
      StackStore.get(id)
    end
  end

  defp call_fallback(:update_stack, %{id: id, attrs: attrs}) do
    if DbStore.available?() do
      DbStore.update_stack(id, attrs)
    else
      StackStore.update(id, attrs)
    end
  end

  defp call_fallback(:validate_stack, %{id: id}) do
    get_fn = if DbStore.available?(), do: &DbStore.get_stack/1, else: &StackStore.get/1

    with {:ok, stack} <- get_fn.(id) do
      report = ValidationEngine.validate(stack)
      {:ok, Map.put(report, :stack, stack)}
    end
  end

  defp call_fallback(:security_scan, %{id: id}) do
    get_fn = if DbStore.available?(), do: &DbStore.get_stack/1, else: &StackStore.get/1

    with {:ok, stack} <- get_fn.(id) do
      report = SecurityScanner.scan(stack)
      {:ok, report}
    end
  end

  defp call_fallback(:gap_analysis, %{id: id}) do
    get_fn = if DbStore.available?(), do: &DbStore.get_stack/1, else: &StackStore.get/1

    with {:ok, stack} <- get_fn.(id) do
      report = GapAnalyzer.analyze(stack)
      {:ok, report}
    end
  end
end
