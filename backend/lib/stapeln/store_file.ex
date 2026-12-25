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
    * A file left by a version that used `/tmp` is moved in; see `move_in/3`.
    * If something else changed the file, it is read again before the next
      request, so that change is not overwritten.

  Two servers must still not share a file: a change made in the instant between
  the check and the rename would be lost.

  A store with `path: nil` lives in memory only.
  """

  import Bitwise, only: [&&&: 2]

  require Logger

  @enforce_keys [:path, :empty, :decode, :encode]
  defstruct [:path, :old_path, :empty, :decode, :encode, :stamp, data: nil]

  @type reason :: :store_unreadable | :store_write_failed
  @type t :: %__MODULE__{}

  @doc """
  Opens a store. Options:

    * `:path` - the file, or nil to keep the data in memory only
    * `:old_path` - where an earlier version kept the file, if there was one
    * `:empty` - the data of a store that has no file yet
    * `:decode` - turns the parsed JSON into data, and raises if it is not a
      store this version understands completely
    * `:encode` - turns the data into something Jason can write

  A damaged file is logged here, when the server starts, and refused later.
  """
  @spec open(keyword()) :: t()
  def open(options) do
    store = struct!(__MODULE__, options)
    if store.path && store.old_path, do: warn_about_leftover(store)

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
      {:error, :enoent} when store.data == nil -> start(store)
      # The file was removed while the server ran. Memory is now the only copy,
      # and the next change writes it back.
      {:error, :enoent} -> {:ok, store}
      {:error, reason} -> refuse(store, "#{:file.format_error(reason)}")
    end
  end

  defp start(store) do
    case store.old_path && move_in(store.path, store.old_path, &store.decode.(Jason.decode!(&1))) do
      :moved -> refresh(store)
      {:error, reason} -> {:error, reason}
      _nothing_to_move -> {:ok, %{store | data: store.empty}}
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

  # -- Moving in a file from an earlier version --------------------------------

  @doc """
  Moves `old` to `path`, unless `path` already exists.

  `check` is given the contents and raises if they are not usable. The old file is
  removed only after its contents are safely in the new place. If it is damaged or
  cannot be copied, it stays where it is and the store is refused: starting empty
  would look to the user as if their data had gone.

  A file owned by another account is not moved. `/tmp` is open to everyone, so
  anyone could have left it there, with accounts of their own choosing in it. It
  is reported in the log instead.
  """
  @spec move_in(Path.t(), Path.t(), (binary() -> term())) ::
          :moved | :nothing_to_move | {:error, reason()}
  def move_in(path, old, check) do
    with {:error, :enoent} <- File.stat(path),
         {:ok, _stat} <- File.lstat(old) do
      target = follow_links(path)
      temporary = temporary_name(target)
      result = copy_in(temporary, target, old, check)
      _ = File.rm(temporary)
      finish_move(result, old, path)
    else
      _new_file_exists_or_old_one_does_not -> :nothing_to_move
    end
  end

  # The empty temporary file also shows which account this server runs as.
  defp copy_in(temporary, target, old, check) do
    with :ok <- make_directory(Path.dirname(target)),
         :ok <- write_new(temporary, 0o600, ""),
         :ok <- same_owner(temporary, old),
         {:ok, _stamp} <- stamp(old),
         {:ok, body} <- File.read(old),
         :ok <- check_contents(check, body),
         :ok <- File.rm(temporary),
         :ok <- write_new(temporary, 0o600, body) do
      # Unlike a rename, a link fails if the target exists. If two requests or
      # servers get here together, neither replaces what the other has saved.
      File.ln(temporary, target)
    end
  end

  defp finish_move(:ok, old, path) do
    Logger.warning("moved saved data from #{old} to #{path}")

    with {:error, reason} <- File.rm(old) do
      Logger.warning(
        "#{old} could not be removed (#{describe(reason)}); only #{path} is used now"
      )
    end

    :moved
  end

  defp finish_move({:error, :eexist}, _old, _path), do: :nothing_to_move

  defp finish_move({:error, :another_owner}, old, path) do
    Logger.error(
      "ignored #{old}: it belongs to another account, so it may not be yours. " <>
        "If it is, copy it to #{path} and restart."
    )

    :nothing_to_move
  end

  defp finish_move({:error, reason}, old, path) do
    Logger.error(
      "saved data in #{old} could not be moved to #{path}: #{describe(reason)}. " <>
        "It has been left unchanged. Repair it, or move it away to start with an empty store."
    )

    {:error, :store_unreadable}
  end

  defp check_contents(check, body) do
    check.(body)
    :ok
  rescue
    error -> {:error, error}
  end

  # Both the entry itself and what it points to, in case it is a link.
  defp same_owner(ours, old) do
    with {:ok, %{uid: uid}} <- File.stat(ours),
         {:ok, %{uid: ^uid}} <- File.lstat(old),
         {:ok, %{uid: ^uid}} <- File.stat(old) do
      :ok
    else
      {:error, reason} -> {:error, reason}
      {:ok, _stat} -> {:error, :another_owner}
    end
  end

  defp warn_about_leftover(store) do
    if File.exists?(store.path) and File.exists?(store.old_path) do
      Logger.warning("#{store.path} is used; #{store.old_path} also exists and is ignored")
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
    temporary = temporary_name(target)

    with :ok <- make_directory(Path.dirname(target)),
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

  defp temporary_name(target) do
    "#{target}.#{Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)}.tmp"
  end

  @doc "Creates a directory that only its owner can open. One that exists is left as it is."
  @spec make_directory(Path.t()) :: :ok | {:error, term()}
  def make_directory(directory) do
    if File.dir?(directory) do
      :ok
    else
      with :ok <- File.mkdir_p(directory), do: File.chmod(directory, 0o700)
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
