# SPDX-License-Identifier: MPL-2.0
defmodule Stapeln.FakeVeriSimDB do
  @moduledoc "As much of VeriSimDB as an account needs, holding one user in an agent."

  use Plug.Router
  plug :match
  plug :dispatch

  get("/health", do: send_resp(conn, 200, ""))

  match _ do
    {:ok, body, conn} = read_body(conn)
    send_resp(conn, 200, Agent.get_and_update(__MODULE__, &answer(conn, body, &1)))
  end

  defp answer(_conn, _body, broken) when is_binary(broken), do: {broken, broken}

  defp answer(%{method: "PUT"}, body, octad) do
    sent = Jason.decode!(body)
    octad = Map.merge(octad, Map.take(sent, ["metadata", "title"]))
    {Jason.encode!(octad), octad}
  end

  defp answer(%{path_info: path}, _body, octad) do
    {Jason.encode!(if(List.last(path) == "7", do: octad, else: [octad])), octad}
  end
end
