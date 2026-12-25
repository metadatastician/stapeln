# SPDX-License-Identifier: MPL-2.0
defmodule Stapeln.NativeBridge do
  @moduledoc """
  Single API boundary for ABI/FFI interaction.

  Contract source of truth:
  - Idris2 ABI definitions: `src/abi/Types.idr`, `src/abi/Foreign.idr`
  - Zig FFI implementation: `ffi/zig/src/main.zig`

  If `STAPELN_NATIVE_FFI_BIN` is set, that program holds the stacks and every
  failure is returned to the caller: nothing is read from or saved to another
  store. It saves to `STAPELN_NATIVE_STORE`, or else to `native-stacks.json` in the
  directory described in `Stapeln.DataDir`.

  If it is not set, this module tries `Stapeln.DbStore` (VeriSimDB) and finally
  falls back to the GenServer stores.
  """

  require Logger

  alias Stapeln.DataDir
  alias Stapeln.DbStore
  alias Stapeln.StackStore
  alias Stapeln.StoreFile
  alias Stapeln.ValidationEngine
  alias Stapeln.SecurityScanner
  alias Stapeln.GapAnalyzer
  alias Stapeln.BuildSimulator
  alias Stapeln.WhatIfEngine
  alias Stapeln.SupplyChainAnalyzer

  @type op ::
          :list_stacks
          | :create_stack
          | :get_stack
          | :update_stack
          | :validate_stack
          | :security_scan
          | :gap_analysis
          | :build_simulate
          | :what_if
          | :supply_chain

  @spec backend() :: :zig_cli | :elixir
  def backend do
    case native_bin() do
      nil -> :elixir
      _ -> :zig_cli
    end
  end

  @spec list_stacks() :: {:ok, [map()]} | {:error, term()}
  def list_stacks do
    dispatch(:list_stacks, %{})
  end

  @spec create_stack(map()) :: {:ok, map()} | {:error, term()}
  def create_stack(attrs) when is_map(attrs) do
    dispatch(:create_stack, attrs)
  end

  @spec get_stack(pos_integer()) :: {:ok, map()} | {:error, term()}
  def get_stack(id) when is_integer(id) and id > 0 do
    dispatch(:get_stack, %{id: id})
  end

  @spec update_stack(pos_integer(), map()) :: {:ok, map()} | {:error, term()}
  def update_stack(id, attrs) when is_integer(id) and id > 0 and is_map(attrs) do
    dispatch(:update_stack, %{id: id, attrs: attrs})
  end

  @spec validate_stack(pos_integer()) :: {:ok, map()} | {:error, term()}
  def validate_stack(id) when is_integer(id) and id > 0 do
    dispatch(:validate_stack, %{id: id})
  end

  @spec security_scan(pos_integer()) :: {:ok, map()} | {:error, term()}
  def security_scan(id) when is_integer(id) and id > 0 do
    with {:ok, stack} <- get_stack(id), do: {:ok, SecurityScanner.scan(stack)}
  end

  @spec gap_analysis(pos_integer()) :: {:ok, map()} | {:error, term()}
  def gap_analysis(id) when is_integer(id) and id > 0 do
    with {:ok, stack} <- get_stack(id), do: {:ok, GapAnalyzer.analyze(stack)}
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

  # When the binary is configured it is the only store. Falling back after a
  # failure would save a second copy somewhere the binary never looks, or
  # answer from a store that does not hold the stack.
  defp dispatch(op, payload) do
    case native_bin() do
      nil -> call_fallback(op, payload)
      bin -> call_native(bin, op, payload)
    end
  end

  defp call_native(bin, op, payload) do
    with path when is_binary(path) <- System.find_executable(bin),
         {:ok, store} <- native_store(),
         {output, 0} <-
           System.cmd(path, [Atom.to_string(op), Jason.encode!(payload)],
             env: [{"STAPELN_NATIVE_STORE", store}]
           ),
         {:ok, reply} <- Jason.decode(output) do
      decode_native(op, reply)
    else
      nil ->
        native_error(op, :native_unavailable, "#{bin} is not an executable")

      {:error, %Jason.DecodeError{}} ->
        native_error(op, :native_protocol_error, "reply is not JSON")

      {:error, :store_unreadable} ->
        {:error, :store_unreadable}

      {_output, status} ->
        native_error(op, :native_unavailable, "exit status #{status}")
    end
  rescue
    # System.cmd raises when the program cannot be started, for example because
    # the payload is longer than the system allows for one argument.
    error in ErlangError -> native_error(op, :native_unavailable, inspect(error.original))
  end

  @doc """
  The store file the native program is given, moving in one left by a version that
  used `/tmp`. The program has no default of its own, so this alone decides.
  """
  @spec native_store() :: {:ok, Path.t()} | {:error, StoreFile.reason()}
  def native_store do
    case System.get_env("STAPELN_NATIVE_STORE") do
      unset when unset in [nil, ""] ->
        path = DataDir.path("native-stacks.json")
        old = DataDir.old_path("native-stacks.json")

        case StoreFile.move_in(path, old, &check_native_store!/1) do
          {:error, reason} -> {:error, reason}
          _moved_or_nothing_to_move -> {:ok, path}
        end

      path ->
        {:ok, path}
    end
  end

  # Enough to tell a whole store from a damaged one. The program checks the rest.
  defp check_native_store!(contents) do
    %{"next_id" => _, "stacks" => stacks} = Jason.decode!(contents)
    true = is_list(stacks)
  end

  defp native_error(op, reason, detail) do
    Logger.error("native bridge #{op} failed (#{reason}): #{detail}")
    {:error, reason}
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

  defp decode_native(_op, %{"error" => "not_found"}), do: {:error, :not_found}
  # The caller sent something the binary cannot store: a string means "bad request".
  defp decode_native(_op, %{"error" => "invalid_payload"}), do: {:error, "invalid stack data"}

  defp decode_native(op, %{"error" => "store_unreadable"}),
    do: native_error(op, :store_unreadable, "the store file exists but cannot be read")

  defp decode_native(op, %{"error" => "store_write_failed"}),
    do: native_error(op, :store_write_failed, "the store file could not be saved")

  defp decode_native(op, %{"error" => "store_full"}),
    do: native_error(op, :store_full, "the store file has reached its size limit")

  defp decode_native(op, reply),
    do:
      native_error(
        op,
        :native_protocol_error,
        "unexpected reply with keys #{inspect(reply_keys(reply))}"
      )

  defp reply_keys(reply) when is_map(reply), do: Map.keys(reply)
  defp reply_keys(_reply), do: []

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
    for key <- [:name, :kind, :port, :depends_on],
        value = service[Atom.to_string(key)],
        into: %{} do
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

  # nil when the binary is not configured. A configured path that does not run is
  # an error, reported by call_native/3, not a reason to use another store.
  defp native_bin do
    case System.get_env("STAPELN_NATIVE_FFI_BIN") do
      unset when unset in [nil, ""] -> nil
      path -> path
    end
  end

  defp call_fallback(:list_stacks, _payload) do
    if DbStore.available?() do
      DbStore.list_stacks()
    else
      StackStore.list()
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
end
