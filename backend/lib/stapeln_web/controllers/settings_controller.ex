# SPDX-License-Identifier: MPL-2.0
# settings_controller.ex - User settings endpoints for stapeln

defmodule StapelnWeb.SettingsController do
  use StapelnWeb, :controller

  import StapelnWeb.StoreError

  alias Stapeln.SettingsStore

  @doc "GET /api/settings"
  def show(conn, _params) do
    case SettingsStore.get() do
      {:ok, settings} -> json(conn, %{data: settings})
      {:error, reason} when is_store_error(reason) -> store_failed(conn, "settings")
    end
  end

  @doc "PUT /api/settings"
  def update(conn, params) do
    # Accept settings from the top-level params (Phoenix strips the wrapper)
    settings =
      params
      |> Map.take(["theme", "defaultRuntime", "autoSave", "backendUrl"])
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()

    case SettingsStore.update(settings) do
      {:ok, updated} ->
        json(conn, %{data: updated})

      {:error, reason} when is_store_error(reason) ->
        store_failed(conn, "settings")

      {:error, reason} ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: to_string(reason)})
    end
  end
end
