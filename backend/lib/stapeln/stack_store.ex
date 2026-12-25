# SPDX-License-Identifier: MPL-2.0
defmodule Stapeln.StackStore do
  @moduledoc """
  Stacks, held in memory and saved to one JSON file.

  All API entrypoints route through `Stapeln.NativeBridge`; this store is used
  when neither the native program nor VeriSimDB is configured. See
  `Stapeln.StoreFile` for what happens when the file is damaged or cannot be
  saved: every function here can return its errors.

  The file is `stacks.json` in the directory described in `Stapeln.DataDir`. To put
  it elsewhere, set `config :stapeln, stack_store_file: path`, or nil to keep
  the stacks in memory only.
  """

  use GenServer

  alias Stapeln.DataDir
  alias Stapeln.StoreFile

  @type service :: %{optional(atom()) => term()}
  @type stack :: %{
          id: pos_integer(),
          name: String.t(),
          description: String.t() | nil,
          services: [service()],
          design: map() | nil,
          created_at: DateTime.t(),
          updated_at: DateTime.t()
        }

  @name __MODULE__
  @empty %{next_id: 1, stacks: %{}}

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: @name)
  end

  @spec create(map()) :: {:ok, stack()} | {:error, StoreFile.reason()}
  def create(attrs) when is_map(attrs) do
    GenServer.call(@name, {:create, attrs})
  end

  @spec list() :: {:ok, [stack()]} | {:error, StoreFile.reason()}
  def list do
    GenServer.call(@name, :list)
  end

  @spec get(pos_integer()) :: {:ok, stack()} | {:error, :not_found | StoreFile.reason()}
  def get(id) when is_integer(id) and id > 0 do
    GenServer.call(@name, {:get, id})
  end

  @spec update(pos_integer(), map()) :: {:ok, stack()} | {:error, :not_found | StoreFile.reason()}
  def update(id, attrs) when is_integer(id) and id > 0 and is_map(attrs) do
    GenServer.call(@name, {:update, id, attrs})
  end

  @spec reset!() :: :ok | {:error, StoreFile.reason()}
  def reset! do
    GenServer.call(@name, :reset)
  end

  @impl true
  def init(_opts) do
    {:ok, StoreFile.open([empty: @empty, decode: &decode/1, encode: &encode/1] ++ location())}
  end

  defp location do
    :stapeln |> Application.fetch_env(:stack_store_file) |> DataDir.location("stacks.json")
  end

  @impl true
  def handle_call(request, _from, store) do
    {reply, store} = StoreFile.run(store, &apply_request(request, &1))
    {:reply, reply, store}
  end

  # Each clause takes the current data and returns the reply and the new data.

  defp apply_request({:create, attrs}, %{next_id: id} = data) do
    now = now()

    stack = %{
      id: id,
      name: fetch(attrs, :name) || "stack-#{id}",
      description: fetch(attrs, :description),
      services: normalize_services(fetch(attrs, :services) || []),
      design: fetch(attrs, :design),
      created_at: now,
      updated_at: now
    }

    {{:ok, stack}, %{next_id: id + 1, stacks: Map.put(data.stacks, id, stack)}}
  end

  defp apply_request(:list, data) do
    {{:ok, data.stacks |> Map.values() |> Enum.sort_by(& &1.id)}, data}
  end

  defp apply_request({:get, id}, data) do
    case Map.fetch(data.stacks, id) do
      {:ok, stack} -> {{:ok, stack}, data}
      :error -> {{:error, :not_found}, data}
    end
  end

  defp apply_request({:update, id, attrs}, data) do
    case Map.fetch(data.stacks, id) do
      {:ok, stack} ->
        updated =
          stack
          |> maybe_put(:name, fetch(attrs, :name))
          |> maybe_put(:description, fetch(attrs, :description))
          |> maybe_put(:design, fetch(attrs, :design))
          |> maybe_put_services(fetch(attrs, :services))
          |> Map.put(:updated_at, now())

        {{:ok, updated}, put_in(data.stacks[id], updated)}

      :error ->
        {{:error, :not_found}, data}
    end
  end

  defp apply_request(:reset, _data), do: {:ok, @empty}

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)

  defp fetch(attrs, key) do
    Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key))
  end

  defp maybe_put(stack, _field, nil), do: stack
  defp maybe_put(stack, field, value), do: Map.put(stack, field, value)

  defp maybe_put_services(stack, nil), do: stack

  defp maybe_put_services(stack, services) do
    Map.put(stack, :services, normalize_services(services))
  end

  defp normalize_services(services) when is_list(services) do
    Enum.map(services, fn service ->
      if is_map(service) do
        %{
          name: fetch(service, :name) || "unnamed-service",
          kind: fetch(service, :kind) || "unknown",
          port: fetch(service, :port),
          depends_on: fetch(service, :depends_on)
        }
        |> Enum.reject(fn {_k, value} -> is_nil(value) end)
        |> Map.new()
      else
        %{
          name: "unnamed-service",
          kind: "unknown"
        }
      end
    end)
  end

  defp normalize_services(_), do: []

  # -- File format -----------------------------------------------------------

  defp encode(data) do
    %{
      next_id: data.next_id,
      stacks:
        Map.new(data.stacks, fn {id, stack} ->
          {id,
           %{
             stack
             | created_at: DateTime.to_iso8601(stack.created_at),
               updated_at: DateTime.to_iso8601(stack.updated_at)
           }}
        end)
    }
  end

  defp decode(json) do
    %{"next_id" => next_id, "stacks" => saved} = StoreFile.only_keys!(json, ~w(next_id stacks))
    true = is_integer(next_id)

    stacks =
      Map.new(saved, fn {key, stack} -> {String.to_integer(key), decode_stack(key, stack)} end)

    # An id that is already taken would overwrite that stack.
    %{next_id: Enum.max([next_id | Enum.map(Map.keys(stacks), &(&1 + 1))]), stacks: stacks}
  end

  @fields ~w(id name description services design created_at updated_at)

  defp decode_stack(key, stack) do
    %{"id" => id, "name" => name, "created_at" => created_at, "updated_at" => updated_at} =
      StoreFile.only_keys!(stack, @fields)

    true = Integer.to_string(id) == key

    %{
      id: id,
      name: name,
      description: stack["description"],
      services: Enum.map(stack["services"] || [], &decode_service/1),
      design: stack["design"],
      created_at: decode_time(created_at),
      updated_at: decode_time(updated_at)
    }
  end

  @service_fields %{
    "name" => :name,
    "kind" => :kind,
    "port" => :port,
    "depends_on" => :depends_on
  }

  # Fields this version does not use stay as they are, so saving keeps them.
  defp decode_service(service) when is_map(service) do
    Map.new(service, fn {key, value} -> {Map.get(@service_fields, key, key), value} end)
  end

  defp decode_time(value) do
    {:ok, time, _offset} = DateTime.from_iso8601(value)
    time
  end
end
