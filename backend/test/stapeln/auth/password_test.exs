# SPDX-License-Identifier: MPL-2.0
defmodule Stapeln.Auth.PasswordTest do
  # Changes application configuration.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Stapeln.Auth.FreeMemory
  alias Stapeln.Auth.Password

  @moduletag :capture_log

  setup do
    before = Application.get_env(:stapeln, Password)
    on_exit(fn -> Application.put_env(:stapeln, Password, before) end)
  end

  defp settings(changes), do: Application.put_env(:stapeln, Password, changes)
  defp sha256(password), do: :crypto.hash(:sha256, password) |> Base.encode16(case: :lower)

  # One stand-in for the strength that ships: this really takes 2 GiB.
  test "what ships meets the cryptography policy" do
    Application.delete_env(:stapeln, Password)
    # RFC 9106, first recommended option: 1 pass, 2 GiB (2^21 KiB), 4 lanes.
    assert Password.settings() == [t_cost: 1, m_cost: 21, parallelism: 4]

    assert {:ok, record} = Password.hash("correct horse")
    assert ["", "argon2id", "v=19", "m=2097152,t=1,p=4", salt, tag] = String.split(record, "$")
    assert byte_size(Base.decode64!(salt, padding: false)) == 16
    assert byte_size(Base.decode64!(tag, padding: false)) == 32
    assert :ok == Password.verify("correct horse", record)
  end

  test "the same password gives a different record each time" do
    {:ok, one} = Password.hash("correct horse")
    {:ok, other} = Password.hash("correct horse")

    assert one != other
    assert :ok == Password.verify("correct horse", one)
    assert :ok == Password.verify("correct horse", other)
    assert {:error, :mismatch} == Password.verify("wrong horse", one)
  end

  test "a record made with less still works and is reported as outdated" do
    settings(m_cost: 8)
    {:ok, record} = Password.hash("correct horse")

    for more <- [[m_cost: 9], [m_cost: 8, t_cost: 2]] do
      settings(more)
      assert :outdated == Password.verify("correct horse", record)
      assert {:error, :mismatch} == Password.verify("wrong horse", record)
    end
  end

  test "lowering the settings does not weaken a stronger record" do
    settings(m_cost: 12)
    {:ok, record} = Password.hash("correct horse")
    settings(m_cost: 10, t_cost: 3)
    assert :ok == Password.verify("correct horse", record)
  end

  test "a record from before Argon2id is outdated, and only its own password fits" do
    assert :outdated == Password.verify("correct horse", sha256("correct horse"))
    assert {:error, :mismatch} == Password.verify("wrong horse", sha256("correct horse"))
    # The record is not itself a password.
    assert {:error, :mismatch} ==
             Password.verify(sha256("correct horse"), sha256("correct horse"))
  end

  test "nothing fits a record that is not recognised" do
    for record <- ["", "x", "$argon2id$", "$argon2i$v=19$m=256,t=1,p=1$c2FsdHNhbHQ$aGFzaA"] do
      assert {:error, :mismatch} == Password.verify("", record)
      assert {:error, :mismatch} == Password.verify("correct horse", record)
    end
  end

  describe "every failed check does the work of a current one" do
    setup do
      settings(m_cost: 16)
      :ok
    end

    test "whatever the record is" do
      {:ok, record} = Password.hash("correct horse")
      work = fn check -> elem(:timer.tc(check), 0) end
      {:ok, _} = Password.hash("warm up")
      known = work.(fn -> Password.verify("wrong horse", record) end)

      for check <- [
            fn -> Password.verify_nobody("wrong horse") end,
            fn -> Password.verify("wrong horse", sha256("correct horse")) end,
            fn -> Password.verify("wrong horse", "not a record") end
          ] do
        assert {:error, :mismatch} == check.()
        # Far more than the microseconds of a check that skips the work.
        assert work.(check) > known / 5
      end
    end
  end

  test "checks run one at a time, and are refused when too many wait" do
    settings(m_cost: 16)

    results =
      1..60
      |> Task.async_stream(fn _ -> Password.hash("correct horse") end,
        max_concurrency: 60,
        timeout: 60_000
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.any?(results, &match?({:ok, _}, &1))
    assert {:error, :busy} in results
    # And it recovers.
    assert {:ok, _} = Password.hash("correct horse")
  end

  test "a check that needs more memory than there is, is refused and not attempted" do
    # 16 TiB. The log shows that it was this check that refused, not Argon2.
    settings(m_cost: 34)

    log =
      capture_log(fn -> assert {:error, :unavailable} == Password.hash("correct horse") end)

    assert log =~ "of free memory"
    refute log =~ "Argon2 failed"

    settings(m_cost: 10)
    assert {:ok, _} = Password.hash("correct horse")
  end

  test "memory is given in MiB, and less than the policy's takes more passes" do
    assert Password.settings_for_memory!("2048") == [m_cost: 21, t_cost: 1]
    assert Password.settings_for_memory!("4096") == [m_cost: 22, t_cost: 1]
    assert Password.settings_for_memory!("64") == [m_cost: 16, t_cost: 3]

    for wrong <- ["32", "100", "2 GiB", "", "-64"] do
      assert_raise ArgumentError, ~r/power of two/, fn -> Password.settings_for_memory!(wrong) end
    end
  end

  describe "free memory" do
    @describetag :tmp_dir

    test "is the container's if that is less than the machine's", %{tmp_dir: dir} do
      meminfo = Path.join(dir, "meminfo")
      File.write!(meminfo, "MemTotal:  900 kB\nMemAvailable:     500 kB\n")
      assert FreeMemory.kib(meminfo, dir) == 500

      File.write!(Path.join(dir, "memory.max"), "409600\n")
      File.write!(Path.join(dir, "memory.current"), "204800\n")
      File.write!(Path.join(dir, "memory.stat"), "anon 1\ninactive_file 102400\n")
      assert FreeMemory.kib(meminfo, dir) == 300

      File.write!(Path.join(dir, "memory.max"), "max\n")
      assert FreeMemory.kib(meminfo, dir) == 500
    end

    test "is unknown where the system does not say", %{tmp_dir: dir} do
      assert FreeMemory.kib(Path.join(dir, "none"), dir) == :unknown
    end
  end
end
