# SPDX-License-Identifier: MPL-2.0
# settings_store.ex - settings storage for stapeln

defmodule Stapeln.SettingsStore do
  @moduledoc """
  Application settings.

  Uses `Stapeln.DbStore` (VeriSimDB) when available. Otherwise settings are held
  in memory and saved to one JSON file; see `Stapeln.StoreFile` for what happens
  when that file is damaged or cannot be saved.

  The file is `settings.json` in the directory described in `Stapeln.DataDir`. To put
  it elsewhere, set `config :stapeln, settings_store_file: path`, or nil to keep
  the settings in memory only.
  """

  use GenServer

  alias Stapeln.DataDir
  alias Stapeln.DbStore
  alias Stapeln.StoreFile

  @name __MODULE__

  @default_settings %{
    "theme" => "dark",
    "defaultRuntime" => "podman",
    "autoSave" => false,
    "backendUrl" => "/api"
  }

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: @name)
  end

  @spec get() :: {:ok, map()} | {:error, StoreFile.reason()}
  def get do
    if DbStore.available?() do
      {:ok, DbStore.get_settings(nil)}
    else
      GenServer.call(@name, :get)
    end
  end

  @spec update(map()) :: {:ok, map()} | {:error, term()}
  def update(attrs) when is_map(attrs) do
    if DbStore.available?() do
      DbStore.update_settings(nil, attrs)
    else
      GenServer.call(@name, {:update, attrs})
    end
  end

  @impl true
  def init(_opts) do
    {:ok,
     StoreFile.open([empty: @default_settings, decode: &decode/1, encode: & &1] ++ location())}
  end

  defp location do
    :stapeln |> Application.fetch_env(:settings_store_file) |> DataDir.location("settings.json")
  end

  @impl true
  def handle_call(request, _from, store) do
    {reply, store} = StoreFile.run(store, &apply_request(request, &1))
    {:reply, reply, store}
  end

  defp apply_request(:get, settings), do: {{:ok, settings}, settings}

  defp apply_request({:update, attrs}, settings) do
    updated = Map.merge(settings, attrs)
    {{:ok, updated}, updated}
  end

  # Settings this version does not know are kept.
  defp decode(settings) when is_map(settings), do: Map.merge(@default_settings, settings)
end
