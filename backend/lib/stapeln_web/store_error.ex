# SPDX-License-Identifier: MPL-2.0
defmodule StapelnWeb.StoreError do
  @moduledoc """
  The one answer clients get when saved data cannot be read or written: 503.

  The reason is in the server log. The client only needs to know that its own
  request was not at fault.
  """

  import Plug.Conn, only: [put_status: 2]
  import Phoenix.Controller, only: [json: 2]

  @reasons [:store_unreadable, :store_write_failed, :db_error]

  @doc "True for the errors that `Stapeln.StoreFile` and `Stapeln.DbStore` return. Usable in guards."
  defguard is_store_error(reason) when reason in @reasons

  @spec store_failed(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def store_failed(conn, store) do
    conn
    |> put_status(:service_unavailable)
    |> json(%{error: "the #{store} store is unavailable"})
  end
end
