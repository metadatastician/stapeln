# SPDX-License-Identifier: MPL-2.0
# user_store.ex - user storage for stapeln auth

defmodule Stapeln.Auth.UserStore do
  @moduledoc """
  User accounts, held in memory and saved to one JSON file.

  Users are maps with id, email, password_hash and created_at. See
  `Stapeln.StoreFile` for what happens when the file is damaged or cannot be
  saved: every function here can return its errors.

  ## Persistence is DISABLED under `mix test`, on purpose

  It used to persist to `/tmp` in every environment, including test, and that made
  `Stapeln.AuthTest` intermittently fail with `{:error, :email_taken}`.

  The mechanism: the tests build addresses from
  `System.unique_integer([:positive])`, which is unique **within a VM** and
  restarts from a low value on every run. The store, meanwhile, kept the file
  across runs. So a run that wrote `test-3@example.com` left it on disk, and a
  later run generating the same low integer collided with its own history.

  Measured rather than inferred: the accumulated file held `test-3`, `test-7`,
  `test-16`, `test-67`, `test-80` and `test-83` -- all low integers, exactly
  the range a fresh VM reissues. That is why the failure was intermittent and
  why it survived being "not reproducible" several times in a row.

  `/tmp` is also shared between concurrent jobs on the same machine, so the
  file was a cross-run AND cross-process channel between tests that are
  declared `async: true`.

  The file is `users.json` in the directory described in `Stapeln.DataDir`.
  Configure with `config :stapeln, Stapeln.Auth.UserStore, persist_path: nil`
  to keep accounts in memory only, or a path to put the file elsewhere.
  `config/test.exs` sets nil.
  """

  use GenServer

  alias Stapeln.DataDir
  alias Stapeln.StoreFile

  @name __MODULE__

  @doc false
  def persist_path, do: location()[:path]

  defp location do
    :stapeln
    |> Application.get_env(__MODULE__, [])
    |> Keyword.fetch(:persist_path)
    |> DataDir.location("users.json")
  end

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: @name)
  end

  @spec create(String.t(), String.t()) ::
          {:ok, String.t()} | {:error, :email_taken | StoreFile.reason()}
  def create(email, password_hash) do
    # Records travel inside functions, which a crash report shows as #Function<...>.
    call({:create, email, fn -> password_hash end})
  end

  @doc """
  Replaces a password record, if it is still `old`. If it is not, somebody has
  changed it in the meantime and that change stands.
  """
  @spec replace_password_hash(String.t(), String.t(), String.t()) ::
          :ok | {:error, :not_found | :changed | StoreFile.reason()}
  def replace_password_hash(user_id, old, new) do
    call({:replace_password_hash, user_id, fn -> {old, new} end})
  end

  @spec get(String.t()) :: {:ok, map()} | {:error, :not_found | StoreFile.reason()}
  def get(user_id) do
    call({:get, user_id})
  end

  @spec get_by_email(String.t()) :: {:ok, map()} | {:error, :not_found | StoreFile.reason()}
  def get_by_email(email) do
    call({:get_by_email, email})
  end

  defp call(request), do: GenServer.call(@name, request)

  @impl true
  def init(_opts) do
    {:ok,
     StoreFile.open(
       [
         empty: %{next_id: 1, users: %{}, by_email: %{}},
         decode: &decode/1,
         encode: &Map.take(&1, [:next_id, :users])
       ] ++ location()
     )}
  end

  @impl true
  def handle_call(request, _from, store) do
    {reply, store} = StoreFile.run(store, &apply_request(request, &1))
    {:reply, reply, store}
  rescue
    # An error from in here can quote its arguments, and they hold every record.
    # Only its kind and place are passed on.
    error ->
      places = Enum.map(__STACKTRACE__, &without_arguments/1)
      reraise "the account store failed (#{inspect(error.__struct__)})", places
  end

  defp without_arguments({module, function, arguments, location}) when is_list(arguments),
    do: {module, function, length(arguments), Keyword.take(location, [:file, :line])}

  defp without_arguments({module, function, arity, location}),
    do: {module, function, arity, Keyword.take(location, [:file, :line])}

  # What a crash report or `:sys.get_status/1` may show of this process.
  @impl true
  def format_status(status) do
    Map.new(status, fn
      {:log, _events} -> {:log, []}
      {key, _value} when key in [:state, :message] -> {key, :hidden}
      other -> other
    end)
  end

  defp apply_request({:create, email, record}, data) do
    if Map.has_key?(data.by_email, email) do
      {{:error, :email_taken}, data}
    else
      user_id = "user_#{data.next_id}"

      user = %{
        id: user_id,
        email: email,
        password_hash: record.(),
        created_at: DateTime.utc_now() |> DateTime.to_iso8601()
      }

      {{:ok, user_id},
       %{
         next_id: data.next_id + 1,
         users: Map.put(data.users, user_id, user),
         by_email: Map.put(data.by_email, email, user_id)
       }}
    end
  end

  defp apply_request({:replace_password_hash, user_id, records}, data) do
    {old, new} = records.()

    case find(data.users, user_id) do
      {:ok, %{password_hash: ^old}} -> {:ok, put_in(data.users[user_id].password_hash, new)}
      {:ok, _changed} -> {{:error, :changed}, data}
      {:error, :not_found} -> {{:error, :not_found}, data}
    end
  end

  defp apply_request({:get, user_id}, data), do: {find(data.users, user_id), data}

  defp apply_request({:get_by_email, email}, data) do
    with {:ok, user_id} <- find(data.by_email, email) do
      {find(data.users, user_id), data}
    else
      error -> {error, data}
    end
  end

  defp find(map, key) do
    with :error <- Map.fetch(map, key), do: {:error, :not_found}
  end

  defp decode(json) do
    %{"next_id" => next_id, "users" => saved} = StoreFile.only_keys!(json, ~w(next_id users))
    true = is_integer(next_id)
    users = Map.new(saved, fn {id, user} -> {id, decode_user(id, user)} end)
    by_email = Map.new(users, fn {id, user} -> {user.email, id} end)

    # Two accounts with one address would make one of them unreachable.
    true = map_size(by_email) == map_size(users)

    # An id that is already taken would overwrite that account.
    taken = for "user_" <> number <- Map.keys(users), do: String.to_integer(number) + 1
    %{next_id: Enum.max([next_id | taken]), users: users, by_email: by_email}
  end

  defp decode_user(id, user) do
    %{"id" => ^id, "email" => email, "password_hash" => password_hash} =
      StoreFile.only_keys!(user, ~w(id email password_hash created_at))

    true = is_binary(email) and is_binary(password_hash)
    %{id: id, email: email, password_hash: password_hash, created_at: user["created_at"]}
  end
end
