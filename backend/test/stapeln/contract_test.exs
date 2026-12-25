# SPDX-License-Identifier: MPL-2.0
defmodule Stapeln.ContractTest do
  @moduledoc """
  The consumer contract end to end: a design file on disk goes in, the emitted
  files are written, and what is on disk is validated against the report.
  The refusals are the half that matters: a gate that cannot fail is not a gate.
  """
  use ExUnit.Case, async: true

  alias Stapeln.{BundleCodegen, Contract, StackLockCheck}

  @required [author: "A. Author", email: "a@example.org", license: "MPL-2.0", owner: "acme"]
  @good Path.expand("../../../examples/consumer/rsr-template-repo/stapeln.design.json", __DIR__)
  @collides Path.expand("../../smoke/rokur-only.design.json", __DIR__)
  @conflict Path.expand("../../../examples/consumer/port-conflict.design.json", __DIR__)

  defp design(path), do: path |> File.read!() |> Jason.decode!()

  defp sha(bytes), do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  describe "accepted" do
    @tag :tmp_dir
    test "description -> emitted files -> validation", %{tmp_dir: dir} do
      assert {:ok, files, report} = Contract.compile(design(@good), @required)

      assert Enum.sort(Map.keys(files)) == BundleCodegen.bundle_files()
      assert report["verdict"] == "accepted"
      assert report["blocking"] == []

      for {name, bytes} <- files, do: File.write!(Path.join(dir, name), bytes)
      File.write!(Path.join(dir, Contract.report_file()), Contract.encode_report(report))

      # Validate what is on disk, not what is in memory.
      decoded = dir |> Path.join(Contract.report_file()) |> File.read!() |> Jason.decode!()
      assert length(decoded["files"]) == 11

      for %{"name" => name, "sha256" => digest, "bytes" => size} <- decoded["files"] do
        on_disk = File.read!(Path.join(dir, name))
        assert sha(on_disk) == digest, "#{name} differs from the report"
        assert byte_size(on_disk) == size
        refute on_disk =~ ~r/\{\{[A-Z_]+\}\}/
      end

      lock = File.read!(Path.join(dir, "stack.lock"))
      shipped_design = File.read!(Path.join(dir, "stapeln.design.json"))
      assert :ok = StackLockCheck.check(lock, shipped_design)

      assert {:ok, compose} = Toml.decode(File.read!(Path.join(dir, "compose.toml")))
      assert is_map(compose)
      assert Map.has_key?(compose["services"], "app")
      assert File.read!(Path.join(dir, "compose.yaml")) =~ "rokur"
    end

    test "the report names what it did not check" do
      assert {:ok, _files, report} = Contract.compile(design(@good), @required)
      assert Enum.any?(report["not_checked"], &(&1 =~ "verified = false"))
    end

    test "the same design and options compile to the same bytes, bar one comment" do
      opts = @required ++ [generated: "2026-12-25T00:00:00Z"]
      assert {:ok, a, _} = Contract.compile(design(@good), opts)
      assert {:ok, b, _} = Contract.compile(design(@good), opts)
      # Ten of eleven files are byte-identical given `:generated` (manifest.toml
      # within one UTC day: CURRENT_DATE). compose.yaml is not: Stapeln.Codegen
      # stamps a wall-clock "# Generated:" comment that no option pins. Recorded
      # as a defect in docs/CONSUMER-CONTRACT.adoc; this asserts what is true.
      assert Map.delete(a, "compose.yaml") == Map.delete(b, "compose.yaml")
      strip = fn yaml -> String.replace(yaml, ~r/^# Generated: .*$/m, "") end
      assert strip.(a["compose.yaml"]) == strip.(b["compose.yaml"])
      assert a["compose.yaml"] =~ ~r/^# Generated: /m
    end
  end

  describe "refused" do
    test "two services on one port: no files, a blocking finding" do
      assert {:refused, report} = Contract.compile(design(@conflict), @required)
      assert report["verdict"] == "refused"
      assert report["files"] == []
      assert report["checks"] == []
      assert "services.port_conflict.7658" in report["blocking"]
    end

    test "a dependency cycle" do
      cyclic =
        design(@good)
        |> put_in(["canvas", "components"], [
          %{"id" => "a", "type" => "Rokur", "config" => %{"port" => "7001"}},
          %{"id" => "b", "type" => "Svalinn", "config" => %{"port" => "7002"}}
        ])
        |> put_in(["canvas", "connections"], [
          %{"from" => "a", "to" => "b"},
          %{"from" => "b", "to" => "a"}
        ])

      assert {:refused, report} = Contract.compile(cyclic, @required)
      assert "services.circular_dependency" in report["blocking"]
    end

    test "an empty canvas" do
      empty = put_in(design(@good), ["canvas", "components"], [])
      assert {:refused, report} = Contract.compile(empty, @required)
      assert "services.empty" in report["blocking"]
    end

    test "a document that is not a design" do
      assert {:refused, report} = Contract.compile(%{"hello" => "world"}, @required)
      assert report["blocking"] == ["design.invalid"]
    end
  end

  test "a service named like a fixed template table is an error, not a broken compose.toml" do
    # Known defect, recorded rather than hidden: compose.toml has a fixed
    # [services.rokur], so a first service called "rokur" duplicates the table.
    # The emitter still produces the file; the contract refuses to hand it on.
    assert {:error, reason} = Contract.compile(design(@collides), @required)
    assert reason =~ "compose"
    assert reason =~ "not valid TOML"
  end

  test "missing provenance metadata is an error, not a default" do
    assert {:error, reason} = Contract.compile(design(@good), author: "A")
    assert reason =~ "email"
  end
end

defmodule Stapeln.ContractSecurityScanTest do
  use ExUnit.Case, async: true

  alias Stapeln.{Contract, SecurityScanner}

  @required [author: "A. Author", email: "a@example.org", license: "MPL-2.0", owner: "acme"]
  @good Path.expand("../../../examples/consumer/rsr-template-repo/stapeln.design.json", __DIR__)

  defp design, do: @good |> File.read!() |> Jason.decode!()

  test "the scanner reads string-keyed, design-derived services" do
    report = SecurityScanner.scan(%{"services" => [%{"name" => "db", "kind" => "postgres", "port" => 5432}]})
    assert Enum.any?(report.vulnerabilities, &(&1.severity == "critical"))
  end

  test "the scanner raises on a stack it cannot read" do
    assert_raise ArgumentError, fn -> SecurityScanner.scan(%{"hello" => "world"}) end
    assert_raise ArgumentError, fn -> SecurityScanner.scan(%{"services" => "nope"}) end
  end

  test "an insecure design is refused: an exposed database" do
    insecure =
      put_in(design(), ["canvas", "components"], [
        %{"id" => "db", "type" => "postgres", "config" => %{"port" => "5432"}}
      ])
      |> put_in(["canvas", "connections"], [])

    assert {:refused, report} = Contract.compile(insecure, @required)
    assert Enum.any?(report["blocking"], &String.starts_with?(&1, "security."))
    assert report["files"] == []
  end

  test "a clean design passes, with the scan recorded as run" do
    assert {:ok, _files, report} = Contract.compile(design(), @required)
    assert "security_scan.no_critical" in report["checks"]
  end
end
