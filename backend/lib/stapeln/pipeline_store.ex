# SPDX-License-Identifier: MPL-2.0
defmodule Stapeln.PipelineStore do
  @moduledoc """
  Saved assembly pipelines, held in memory and saved to one JSON file.

  See `Stapeln.StoreFile` for what happens when the file is damaged or cannot be
  saved: every function here can return its errors.

  The file is `pipelines.json` in the directory described in `Stapeln.DataDir`. To put
  it elsewhere, set `config :stapeln, pipeline_store_file: path`, or nil to keep
  the pipelines in memory only.
  """

  use GenServer

  alias Stapeln.DataDir
  alias Stapeln.StoreFile

  @type pipeline_record :: %{
          id: pos_integer(),
          name: String.t(),
          description: String.t() | nil,
          pipeline: map(),
          validation: map() | nil,
          created_at: String.t(),
          updated_at: String.t()
        }

  @name __MODULE__
  @empty %{next_id: 1, pipelines: %{}}

  # ---------------------------------------------------------------------------
  # Client API
  # ---------------------------------------------------------------------------

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: @name)
  end

  @spec create(map()) :: {:ok, pipeline_record()} | {:error, StoreFile.reason()}
  def create(attrs) when is_map(attrs) do
    GenServer.call(@name, {:create, attrs})
  end

  @spec list() :: {:ok, [pipeline_record()]} | {:error, StoreFile.reason()}
  def list do
    GenServer.call(@name, :list)
  end

  @spec get(pos_integer()) ::
          {:ok, pipeline_record()} | {:error, :not_found | StoreFile.reason()}
  def get(id) when is_integer(id) and id > 0 do
    GenServer.call(@name, {:get, id})
  end

  @spec update(pos_integer(), map()) ::
          {:ok, pipeline_record()} | {:error, :not_found | StoreFile.reason()}
  def update(id, attrs) when is_integer(id) and id > 0 and is_map(attrs) do
    GenServer.call(@name, {:update, id, attrs})
  end

  @spec delete(pos_integer()) ::
          {:ok, pipeline_record()} | {:error, :not_found | StoreFile.reason()}
  def delete(id) when is_integer(id) and id > 0 do
    GenServer.call(@name, {:delete, id})
  end

  @spec reset!() :: :ok | {:error, StoreFile.reason()}
  def reset! do
    GenServer.call(@name, :reset)
  end

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @impl true
  def init(_opts) do
    {:ok, StoreFile.open([empty: @empty, decode: &decode/1, encode: & &1] ++ location())}
  end

  defp location do
    :stapeln |> Application.fetch_env(:pipeline_store_file) |> DataDir.location("pipelines.json")
  end

  @impl true
  def handle_call(request, _from, store) do
    {reply, store} = StoreFile.run(store, &apply_request(request, &1))
    {:reply, reply, store}
  end

  # Each clause takes the current data and returns the reply and the new data.

  defp apply_request({:create, attrs}, %{next_id: id} = data) do
    now = now()

    record = %{
      id: id,
      name: fetch(attrs, :name) || "pipeline-#{id}",
      description: fetch(attrs, :description),
      pipeline: fetch(attrs, :pipeline) || %{},
      validation: fetch(attrs, :validation),
      created_at: fetch(attrs, :created_at) || now,
      updated_at: fetch(attrs, :updated_at) || now
    }

    {{:ok, record}, %{next_id: id + 1, pipelines: Map.put(data.pipelines, id, record)}}
  end

  defp apply_request(:list, data) do
    {{:ok, data.pipelines |> Map.values() |> Enum.sort_by(& &1.id)}, data}
  end

  defp apply_request({:get, id}, data) do
    {find(data, id), data}
  end

  defp apply_request({:update, id, attrs}, data) do
    with {{:ok, record}, _data} <- {find(data, id), data} do
      updated =
        record
        |> maybe_put(:name, fetch(attrs, :name))
        |> maybe_put(:description, fetch(attrs, :description))
        |> maybe_put(:pipeline, fetch(attrs, :pipeline))
        |> maybe_put(:validation, fetch(attrs, :validation))
        |> Map.put(:updated_at, fetch(attrs, :updated_at) || now())

      {{:ok, updated}, put_in(data.pipelines[id], updated)}
    end
  end

  defp apply_request({:delete, id}, data) do
    {find(data, id), %{data | pipelines: Map.delete(data.pipelines, id)}}
  end

  defp apply_request(:reset, _data), do: {:ok, @empty}

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp find(data, id) do
    with :error <- Map.fetch(data.pipelines, id), do: {:error, :not_found}
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp fetch(attrs, key) do
    Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key))
  end

  defp maybe_put(record, _field, nil), do: record
  defp maybe_put(record, field, value), do: Map.put(record, field, value)

  # ---------------------------------------------------------------------------
  # File format: the data as it is, with ids as text because they are JSON keys
  # ---------------------------------------------------------------------------

  defp decode(json) do
    %{"next_id" => next_id, "pipelines" => saved} =
      StoreFile.only_keys!(json, ~w(next_id pipelines))

    true = is_integer(next_id)

    pipelines =
      Map.new(saved, fn {key, record} -> {String.to_integer(key), decode_record(key, record)} end)

    # An id that is already taken would overwrite that pipeline.
    %{
      next_id: Enum.max([next_id | Enum.map(Map.keys(pipelines), &(&1 + 1))]),
      pipelines: pipelines
    }
  end

  @fields ~w(id name description pipeline validation created_at updated_at)

  defp decode_record(key, record) do
    %{"id" => id, "name" => name, "pipeline" => pipeline} = StoreFile.only_keys!(record, @fields)
    true = Integer.to_string(id) == key
    true = is_map(pipeline)

    %{
      id: id,
      name: name,
      description: record["description"],
      pipeline: pipeline,
      validation: record["validation"],
      created_at: record["created_at"] || "",
      updated_at: record["updated_at"] || ""
    }
  end
end
