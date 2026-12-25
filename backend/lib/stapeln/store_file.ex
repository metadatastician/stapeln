# SPDX-License-Identifier: MPL-2.0
defmodule Stapeln.StoreFile do
  @moduledoc """
  One JSON file holding everything a store knows.

  The stores are GenServers that keep their data in memory and save all of it on
  every change. This module is the only place that reads or writes those files,
  and it keeps these promises:

    * Only a missing file is an empty store. A file that is there but cannot be
      read, parsed or recognised is refused with `:store_unreadable` and never
      written to. Each later call looks again, so repairing the file is enough;
      no restart is needed.
    * A save goes to a temporary file that is then renamed into place, so an
      interrupted save leaves the previous file whole.
    * If a save fails, the change did not happen: the caller gets
      `:store_write_failed` and memory still matches the file.
    * If something else changed the file, it is read again before the next
      request, so that change is not overwritten.

  Two servers must still not share a file: a change made in the instant between
  the check and the rename would be lost.

  A store with `path: nil` lives in memory only.
  """

  import Bitwise, only: [&&&: 2]

  require Logger

  @enforce_keys [:path, :empty, :decode, :encode]
  defstruct [:path, :empty, :decode, :encode, :stamp, data: nil]

  @type reason :: :store_unreadable | :store_write_failed
  @type t :: %__MODULE__{}

  @doc """
  Opens a store. Options:

    * `:path` - the file, or nil to keep the data in memory only
    * `:empty` - the data of a store that has no file yet
    * `:decode` - turns the parsed JSON into data, and raises if it is not a
      store this version understands completely
    * `:encode` - turns the data into something Jason can write

  A damaged file is logged here, when the server starts, and refused later.
  """
  @spec open(keyword()) :: t()
  def open(options) do
    store = struct!(__MODULE__, options)

    case refresh(store) do
      {:ok, store} -> store
      {:error, _reason} -> store
    end
  end

  @doc """
  Runs `fun` on the current data and saves what it returns.

  `fun` gets the data and returns `{reply, data}`. It is not called when the
  store cannot be read, and its reply is replaced when the store cannot be saved.
  """
  @spec run(t(), (term() -> {reply, term()})) :: {reply | {:error, reason()}, t()}
        when reply: term()
  def run(store, fun) do
    with {:ok, current} <- refresh(store),
         {reply, data} = fun.(current.data),
         {:ok, saved} <- save(current, data) do
      {reply, saved}
    else
      {:error, reason} -> {{:error, reason}, store}
    end
  end

  @doc "Raises unless `map` has only the `known` keys, so that saving it again loses nothing."
  @spec only_keys!(map(), [String.t()]) :: map()
  def only_keys!(map, known) when is_map(map) do
    case Map.keys(map) -- known do
      [] -> map
      unknown -> raise ArgumentError, "unknown fields: #{Enum.join(unknown, ", ")}"
    end
  end

  # -- Reading ---------------------------------------------------------------

  defp refresh(%{path: nil, data: nil} = store), do: {:ok, %{store | data: store.empty}}
  defp refresh(%{path: nil} = store), do: {:ok, store}

  defp refresh(store) do
    case stamp(store.path) do
      {:ok, stamp} when stamp == store.stamp -> {:ok, store}
      {:ok, stamp} -> load(store, stamp)
      {:error, :enoent} when store.data == nil -> {:ok, %{store | data: store.empty}}
      # The file was removed while the server ran. Memory is now the only copy,
      # and the next change writes it back.
      {:error, :enoent} -> {:ok, store}
      {:error, reason} -> refuse(store, "#{:file.format_error(reason)}")
    end
  end

  # The stamp is taken before reading. If the file changes in between, the next
  # call sees a different stamp and reads it again.
  defp load(store, stamp) do
    with {:ok, body} <- File.read(store.path),
         {:ok, json} <- Jason.decode(body) do
      {:ok, %{store | data: store.decode.(json), stamp: stamp}}
    else
      {:error, %Jason.DecodeError{position: position}} ->
        refuse(store, "it is not valid JSON (byte #{position})")

      {:error, reason} ->
        refuse(store, "#{:file.format_error(reason)}")
    end
  rescue
    # Decoders raise on anything they do not recognise. Only the kind of error is
    # logged, because its text can quote the user's data.
    error -> refuse(store, "its contents are not a store (#{inspect(error.__struct__)})")
  end

  defp refuse(store, why) do
    Logger.error(
      "store file #{store.path} exists but cannot be used: #{why}. " <>
        "It has been left unchanged. Repair it, or move it away to start with an empty store."
    )

    {:error, :store_unreadable}
  end

  # Reading a device or a pipe could wait for ever, so only plain files count.
  defp stamp(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{type: :regular} = stat} -> {:ok, {stat.inode, stat.size, stat.mtime}}
      {:ok, _directory_or_device} -> {:error, :einval}
      {:error, reason} -> {:error, reason}
    end
  end

  # -- Writing ---------------------------------------------------------------

  defp save(%{data: data} = store, data), do: {:ok, store}
  defp save(%{path: nil} = store, data), do: {:ok, %{store | data: data}}

  defp save(store, data) do
    with {:ok, body} <- Jason.encode(store.encode.(data)),
         :ok <- replace(store.path, body),
         {:ok, stamp} <- stamp(store.path) do
      {:ok, %{store | data: data, stamp: stamp}}
    else
      {:error, reason} ->
        Logger.error("store file #{store.path} could not be saved: #{describe(reason)}")
        {:error, :store_write_failed}
    end
  end

  defp describe(reason) when is_atom(reason), do: "#{:file.format_error(reason)}"
  defp describe(%module{}), do: inspect(module)

  @doc """
  Replaces the contents of `path` in one step.

  A new file can be read by its owner only: the stores hold password hashes and
  API settings. An existing file keeps its mode, and a link keeps pointing at the
  same file.
  """
  @spec replace(Path.t(), iodata()) :: :ok | {:error, term()}
  def replace(path, body) do
    target = follow_links(path)
    temporary = "#{target}.#{Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)}.tmp"

    with :ok <- File.mkdir_p(Path.dirname(target)),
         {:ok, mode} <- mode(target),
         :ok <- write_new(temporary, mode, body),
         :ok <- File.rename(temporary, target) do
      :ok
    else
      {:error, reason} ->
        _ = File.rm(temporary)
        {:error, reason}
    end
  end

  defp mode(path) do
    case File.stat(path) do
      {:ok, stat} -> {:ok, stat.mode &&& 0o777}
      {:error, :enoent} -> {:ok, 0o600}
      {:error, reason} -> {:error, reason}
    end
  end

  defp write_new(path, mode, body) do
    with {:ok, file} <- :file.open(path, [:write, :exclusive, :raw, :binary]) do
      try do
        with :ok <- File.chmod(path, mode),
             :ok <- :file.write(file, body),
             do: :file.sync(file)
      after
        :file.close(file)
      end
    end
  end

  # A rename would replace the link itself.
  defp follow_links(path, remaining \\ 40)
  defp follow_links(path, 0), do: path

  defp follow_links(path, remaining) do
    case File.read_link(path) do
      {:ok, target} -> target |> Path.expand(Path.dirname(path)) |> follow_links(remaining - 1)
      {:error, _not_a_link} -> path
    end
  end
end
