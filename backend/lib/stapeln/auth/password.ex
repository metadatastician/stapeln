# SPDX-License-Identifier: MPL-2.0
defmodule Stapeln.Auth.Password do
  @moduledoc """
  Turns passwords into records that are safe to store, and checks them.

  Records are Argon2id, as the estate cryptography policy requires
  (`standards/3-practice/CRYPTO-POLICY.adoc`), at its minimum strength, the first
  recommended setting of RFC 9106: 1 pass, 2 GiB of memory, 4 lanes, a random
  128-bit salt for each password and a 256-bit tag. OTP's own `:crypto` offers
  only PBKDF2, which the policy does not allow.

  A record is one line of text that names its own parameters and salt:

      $argon2id$v=19$m=2097152,t=1,p=4$<salt>$<tag>

  so the strength can be raised at any time. Records made with less still work, and
  `verify/2` says that they are `:outdated`.

  ## Memory

  Each check needs the full 2 GiB for about a second, so only one runs at a time
  and the rest wait (`run/1`). If too many are waiting the answer is `:busy`. If
  the machine does not have the memory free, the answer is `:unavailable` and the
  log says what to do, because asking for it anyway could end the whole server.

  `STAPELN_ARGON2_MEMORY_MIB` sets another amount. Less than 2048 is below the
  policy and needs an exception there.
  """

  use GenServer

  require Logger

  # m_cost is the base-2 logarithm of the memory in KiB.
  @policy_minimum [t_cost: 1, m_cost: 21, parallelism: 4]
  @salt_bytes 16
  @tag_bytes 32

  @max_waiting 20
  @max_wait_ms 30_000

  @type failure :: :busy | :unavailable

  # -- Settings ----------------------------------------------------------------

  @doc "The parameters new records are made with."
  @spec settings() :: keyword(pos_integer())
  def settings do
    Keyword.merge(@policy_minimum, Application.get_env(:stapeln, __MODULE__, []))
  end

  @doc "The least the cryptography policy allows without an exception."
  @spec policy_minimum() :: keyword(pos_integer())
  def policy_minimum, do: @policy_minimum

  @doc """
  The settings for an amount of memory in MiB, given as text. Below the policy's
  2 GiB, RFC 9106 asks for 3 passes and at least 64 MiB.
  """
  @spec settings_for_memory!(String.t()) :: keyword(pos_integer())
  def settings_for_memory!(text) do
    with {mib, ""} when mib >= 64 <- Integer.parse(text),
         m_cost = round(:math.log2(mib * 1024)),
         true <- Integer.pow(2, m_cost) == mib * 1024 do
      [m_cost: m_cost, t_cost: if(m_cost < @policy_minimum[:m_cost], do: 3, else: 1)]
    else
      _ ->
        raise ArgumentError,
              "STAPELN_ARGON2_MEMORY_MIB must be a power of two, 64 or more; " <>
                "for example 2048, which is the default"
    end
  end

  # -- Making and checking records ---------------------------------------------

  @doc "Makes a record for a new password."
  @spec hash(String.t()) :: {:ok, String.t()} | {:error, failure()}
  def hash(password) when is_binary(password) do
    settings = settings()

    run(memory_kib(settings), fn ->
      Argon2.hash_pwd_salt(password, [salt_len: @salt_bytes, hashlen: @tag_bytes] ++ settings)
    end)
  end

  @doc """
  Checks a password against a stored record.

  `:outdated` also means that the password is right; the caller should replace the
  record. A wrong password always costs as much time as a current record does, so
  the time taken does not show what kind of record an account has.
  """
  @spec verify(String.t(), String.t()) :: :ok | :outdated | {:error, :mismatch | failure()}
  def verify(password, stored) when is_binary(password) and is_binary(stored) do
    case parse(stored) do
      {:argon2id, parameters} -> verify_argon2id(password, stored, parameters)
      :sha256 -> verify_sha256(password, stored)
      :unknown -> verify_nobody(password)
    end
  end

  @doc "Does the work of `verify/2` for an account that does not exist. Never succeeds."
  @spec verify_nobody(String.t()) :: {:error, :mismatch | failure()}
  def verify_nobody(password) do
    with {:ok, _record} <- hash(password), do: {:error, :mismatch}
  end

  defp verify_argon2id(password, stored, parameters) do
    # The comparison inside Argon2 takes the same time wherever the first
    # difference is.
    case run(parameters.memory_kib, fn -> Argon2.verify_pass(password, stored) end) do
      {:ok, true} -> if weaker?(parameters), do: :outdated, else: :ok
      {:ok, false} -> {:error, :mismatch}
      {:error, reason} -> {:error, reason}
    end
  end

  # Records from versions before Argon2id.
  defp verify_sha256(password, stored) do
    given = :crypto.hash(:sha256, password) |> Base.encode16(case: :lower)
    if Plug.Crypto.secure_compare(given, stored), do: :outdated, else: verify_nobody(password)
  end

  @record ~r"\A\$argon2id\$v=19\$m=(\d+),t=(\d+),p=(\d+)\$([A-Za-z0-9+/]+)\$([A-Za-z0-9+/]+)\z"

  defp parse(stored) do
    case Regex.run(@record, stored, capture: :all_but_first) do
      [memory, passes, lanes, salt, tag] ->
        {:argon2id,
         %{
           memory_kib: String.to_integer(memory),
           passes: String.to_integer(passes),
           lanes: String.to_integer(lanes),
           salt_bytes: decoded_size(salt),
           tag_bytes: decoded_size(tag)
         }}

      nil ->
        if stored =~ ~r/\A[0-9a-f]{64}\z/, do: :sha256, else: :unknown
    end
  end

  defp decoded_size(base64), do: div(byte_size(base64) * 3, 4)

  # Weaker in some way and stronger in none. A record that is stronger in any way
  # is kept, so lowering the settings never weakens an existing one.
  defp weaker?(record) do
    settings = settings()

    pairs = [
      {record.memory_kib, memory_kib(settings)},
      {record.passes, settings[:t_cost]},
      {record.lanes, settings[:parallelism]},
      {record.salt_bytes, @salt_bytes},
      {record.tag_bytes, @tag_bytes}
    ]

    Enum.any?(pairs, fn {has, wants} -> has < wants end) and
      not Enum.any?(pairs, fn {has, wants} -> has > wants end)
  end

  defp memory_kib(settings), do: Integer.pow(2, settings[:m_cost])

  # -- One at a time -----------------------------------------------------------

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  # The password travels inside a function, and only there. If this process or the
  # caller fails, the log shows `#Function<...>`.
  defp run(memory_kib, fun) do
    if waiting() >= @max_waiting do
      {:error, :busy}
    else
      deadline = System.monotonic_time(:millisecond) + @max_wait_ms
      GenServer.call(__MODULE__, {:run, memory_kib, fun, deadline}, @max_wait_ms)
    end
  catch
    :exit, _reason -> {:error, :busy}
  end

  defp waiting do
    case Process.whereis(__MODULE__) do
      nil -> 0
      pid -> pid |> Process.info(:message_queue_len) |> elem(1)
    end
  end

  @impl true
  def init(nil) do
    settings = settings()

    if Enum.any?(@policy_minimum, fn {name, least} -> settings[name] < least end) do
      Logger.warning(
        "passwords are hashed with less than the cryptography policy requires " <>
          "(#{div(memory_kib(settings), 1024)} MiB, passes: #{settings[:t_cost]}, " <>
          "lanes: #{settings[:parallelism]}); this needs an exception in its register"
      )
    end

    _ = enough_memory?(memory_kib(settings))
    {:ok, nil}
  end

  @impl true
  def handle_call({:run, memory_kib, fun, deadline}, _from, nil) do
    cond do
      # The caller has already been told that we are busy.
      System.monotonic_time(:millisecond) > deadline -> {:reply, {:error, :busy}, nil}
      enough_memory?(memory_kib) -> {:reply, attempt(fun), nil}
      true -> {:reply, {:error, :unavailable}, nil}
    end
  end

  defp attempt(fun) do
    {:ok, fun.()}
  rescue
    # Argon2 raises ArgumentError with a fixed text, such as "Memory allocation
    # error". Anything else could quote its arguments, so only its kind is logged.
    error in ArgumentError ->
      Logger.error("Argon2 failed: #{error.message}")
      {:error, :unavailable}

    error ->
      Logger.error("Argon2 failed: #{inspect(error.__struct__)}")
      {:error, :unavailable}
  end

  defp enough_memory?(needed_kib) do
    case Stapeln.Auth.FreeMemory.kib() do
      free when is_integer(free) and free < needed_kib ->
        Logger.error(
          "nobody can sign in or register: checking a password needs " <>
            "#{div(needed_kib, 1024)} MiB of free memory and there are #{div(free, 1024)} MiB. " <>
            "Give the server more memory, or set STAPELN_ARGON2_MEMORY_MIB lower."
        )

        false

      _enough_or_unknown ->
        true
    end
  end
end
