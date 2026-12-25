# SPDX-License-Identifier: MPL-2.0
# auth.ex - User authentication context for stapeln

defmodule Stapeln.Auth do
  @moduledoc """
  Authentication context.

  Tries `Stapeln.DbStore` (VeriSimDB) when available, and falls back to
  in-memory `UserStore` otherwise.

  Passwords are stored as described in `Stapeln.Auth.Password`. A record from an
  earlier version, or one made with weaker parameters, is replaced at the next
  successful login.
  """

  require Logger

  alias Stapeln.Auth.{Password, Token, UserStore}
  alias Stapeln.DbStore

  @doc "Register a new user. Returns {:ok, token} or {:error, reason}."
  @spec register(String.t(), String.t()) :: {:ok, String.t()} | {:error, atom()}
  def register(email, password) when is_binary(email) and is_binary(password) do
    email = String.downcase(String.trim(email))

    cond do
      String.length(email) < 3 -> {:error, :invalid_email}
      String.length(password) < 6 -> {:error, :password_too_short}
      true ->
        with {:ok, hashed} <- Password.hash(password),
             {:ok, user_id} <- create_user(email, hashed) do
          {:ok, Token.generate(user_id)}
        end
    end
  end

  defp create_user(email, hashed) do
    if DbStore.available?() do
      DbStore.create_user(email, hashed)
    else
      UserStore.create(email, hashed)
    end
  end

  @doc """
  Login with email and password. Returns {:ok, token} or {:error, reason}.

  A login that fails takes the time of one password check, whether or not the
  account exists.
  """
  @spec login(String.t(), String.t()) :: {:ok, String.t()} | {:error, atom()}
  def login(email, password) when is_binary(email) and is_binary(password) do
    with {:ok, user} <- find_user(email, password) do
      case Password.verify(password, user.password_hash) do
        :ok ->
          {:ok, Token.generate(user.id)}

        :outdated ->
          replace_record(user, password)
          {:ok, Token.generate(user.id)}

        {:error, :mismatch} ->
          {:error, :invalid_credentials}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # For an unknown address, the work of a check is done all the same. A store that
  # fails is not reported as a wrong password, because the account may exist.
  defp find_user(email, password) do
    with {:error, :not_found} <- get_user_by_email(email),
         {:error, :mismatch} <- Password.verify_nobody(password) do
      {:error, :invalid_credentials}
    end
  end

  # The password was right, so the login goes on even if this fails. The next one
  # tries again.
  defp replace_record(user, password) do
    with {:ok, hashed} <- Password.hash(password),
         :ok <- save_record(user, hashed) do
      Logger.info("the password record of #{user.id} was brought up to date")
    else
      {:error, reason} ->
        Logger.warning(
          "the password record of #{user.id} is outdated and could not be replaced (#{reason})"
        )
    end
  end

  defp save_record(user, hashed) do
    if DbStore.available?() do
      DbStore.replace_password_hash(user.id, user.password_hash, hashed)
    else
      UserStore.replace_password_hash(user.id, user.password_hash, hashed)
    end
  end

  @doc "Get user info by ID."
  @spec get_user(String.t()) :: {:ok, map()} | {:error, atom()}
  def get_user(user_id) do
    if DbStore.available?() do
      DbStore.get_user(user_id)
    else
      UserStore.get(user_id)
    end
  end

  @doc "Get user info by email address."
  @spec get_user_by_email(String.t()) :: {:ok, map()} | {:error, atom()}
  def get_user_by_email(email) do
    email = String.downcase(String.trim(email))
    if DbStore.available?() do
      DbStore.get_user_by_email(email)
    else
      UserStore.get_by_email(email)
    end
  end
end
