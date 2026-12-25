# SPDX-License-Identifier: MPL-2.0
defmodule Stapeln.DataDir do
  @moduledoc """
  Where saved data lives.

  `STAPELN_DATA_DIR` names the directory. Without it, the data goes where the
  operating system keeps a user's application data: on Linux
  `$XDG_DATA_HOME/stapeln`, normally `~/.local/share/stapeln`.

  Earlier versions saved everything in `/tmp`, which many systems empty at every
  restart. `old_path/1` names those files so that `Stapeln.StoreFile` can move
  them; see `Stapeln.StoreFile.move_in/3`.
  """

  @old_names %{
    "stacks.json" => "stapeln-stack-store.json",
    "pipelines.json" => "stapeln-pipeline-store.json",
    "users.json" => "stapeln-user-store.json",
    "settings.json" => "stapeln-settings.json",
    "native-stacks.json" => "stapeln-native-store.json",
    "audit.jsonl" => "stapeln-audit.jsonl"
  }

  @doc "The path of one of the files above in the data directory."
  @spec path(String.t()) :: Path.t()
  def path(name) when is_map_key(@old_names, name), do: Path.join(directory(), name)

  @doc """
  The `Stapeln.StoreFile` options for a file. A path configured for that file alone
  is used as it is; nil keeps the data in memory only.
  """
  @spec location({:ok, Path.t() | nil} | :error, String.t()) :: keyword()
  def location({:ok, configured}, _name), do: [path: configured]
  def location(:error, name), do: [path: path(name), old_path: old_path(name)]

  @doc "Where versions that used `/tmp` kept the same file."
  @spec old_path(String.t()) :: Path.t()
  def old_path(name) do
    :stapeln
    |> Application.get_env(:old_data_dir, "/tmp")
    |> Path.join(Map.fetch!(@old_names, name))
  end

  defp directory do
    Application.get_env(:stapeln, :data_dir) || user_data_directory()
  end

  defp user_data_directory do
    to_string(:filename.basedir(:user_data, "stapeln"))
  rescue
    # basedir fails when the account has no home directory.
    MatchError ->
      reraise "no home directory to save data in; set STAPELN_DATA_DIR to a directory " <>
                "that is kept between restarts",
              __STACKTRACE__
  end
end
