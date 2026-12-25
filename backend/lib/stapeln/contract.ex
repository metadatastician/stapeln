# SPDX-License-Identifier: MPL-2.0
defmodule Stapeln.Contract do
  @moduledoc """
  The consumer contract: one stack description in, one gated bundle plus one
  verification report out. No web app, no database, no running server.

  This module adds no schema and no emitter. The input is the existing design
  document (`Stapeln.Design`), the output is the existing eleven-file bundle
  (`Stapeln.BundleCodegen`), and the checks are the existing ones
  (`Stapeln.Design.valid?/1`, `Stapeln.ValidationEngine`,
  `Stapeln.StackLockCheck`). What it adds is the *order* and the *refusal*:
  the path `mix stapeln.bundle` takes emits a bundle for any shape-valid
  design, including one whose services collide on a port. Here a design with a
  blocking finding yields a report and **no files**.

  ## What the report does and does not claim

  `verdict: "accepted"` means: the design is shape-valid, the validation
  engine raised no finding at or above the blocking severity, every template
  token was substituted, and the emitted `stack.lock` passed the structural
  check against the design bytes that shipped beside it. It does **not** mean
  the images were built, signed, scanned or run, and it does not mean any part
  was verified: `stack.lock` records `verified = false` for every part in v1.
  The report says so in `not_checked` rather than leaving it to be inferred.
  """

  alias Stapeln.{BundleCodegen, Design, SecurityScanner, StackLockCheck, ValidationEngine}

  @report_schema 1
  @report_file "stapeln.report.json"
  @blocking [:high, :critical]

  @not_checked [
    "images are not built, pulled, scanned or run",
    "no part is verified: stack.lock records verified = false for every part",
    "nothing is signed: cerro-torre signing and Rekor logging happen downstream",
    "the Idris2 proofs are not consulted by this path"
  ]

  @type report :: map()

  @doc "File name the report is written under, beside the bundle."
  @spec report_file() :: String.t()
  def report_file, do: @report_file

  @doc """
  Compile a decoded design document.

  Returns `{:ok, files, report}` when accepted, `{:refused, report}` when the
  design is invalid or carries a blocking finding (no files), and
  `{:error, reason}` when the bundle options are incomplete.

  `opts` are `Stapeln.BundleCodegen.generate/2`'s options (`:author`,
  `:email`, `:license` and `:owner` required) plus `:name`.
  """
  @spec compile(map(), keyword()) ::
          {:ok, BundleCodegen.bundle(), report()} | {:refused, report()} | {:error, String.t()}
  def compile(design, opts \\ [])

  def compile(design, opts) when is_map(design) and is_list(opts) do
    case Design.valid?(design) do
      :ok ->
        stack = %{
          "name" => Keyword.get(opts, :name) || design_name(design),
          "design" => design,
          "services" => Design.derive_services(design)
        }

        gate(stack, opts)

      {:error, reason} ->
        {:refused, refusal([%{id: "design.invalid", severity: :critical, message: reason, hint: ""}])}
    end
  end

  def compile(_other, _opts) do
    {:refused,
     refusal([
       %{id: "design.invalid", severity: :critical, message: "design is not a JSON object", hint: ""}
     ])}
  end

  defp gate(stack, opts) do
    %{findings: validation} = ValidationEngine.validate(stack)
    findings = validation ++ scanner_findings(stack)

    if Enum.any?(findings, &(&1.severity in @blocking)) do
      {:refused, refusal(findings)}
    else
      emit(stack, findings, opts)
    end
  end

  # The scanner blocks on `critical` only. Its `high` root-container finding
  # fires for every design-derived service, because a design component cannot
  # state a user; blocking on it would refuse every design. It is reported.
  defp scanner_findings(stack) do
    stack
    |> SecurityScanner.scan()
    |> Map.fetch!(:vulnerabilities)
    |> Enum.map(fn vuln ->
      severity = to_string(vuln.severity)

      %{
        id: "security." <> to_string(Map.get(vuln, :id, "finding")),
        severity: if(severity == "critical", do: :critical, else: :scan_advisory),
        scanner_severity: severity,
        message: to_string(Map.get(vuln, :title, "")),
        hint: to_string(Map.get(vuln, :description, ""))
      }
    end)
  end

  defp emit(stack, findings, opts) do
    bundle_opts =
      Keyword.take(opts, [:author, :email, :license, :owner, :version, :repo, :forge, :registry, :generated, :catalogue])

    with {:ok, files} <- BundleCodegen.generate(stack, bundle_opts),
         :ok <- toml_decodes(files),
         :ok <- StackLockCheck.check(files["stack.lock"], files["stapeln.design.json"]) do
      {:ok, files, report("accepted", findings, files)}
    end
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end

  # Every emitted TOML file is decoded with a real decoder. The templates are
  # token-substituted text, so a service named like one of their fixed tables
  # (`rokur`, `svalinn`) yields a duplicate table that only a decoder notices.
  defp toml_decodes(files) do
    files
    |> Enum.filter(fn {name, _} -> String.ends_with?(name, [".toml", ".lock"]) end)
    |> Enum.sort()
    |> Enum.find_value(:ok, fn {name, bytes} ->
      case Toml.decode(bytes) do
        {:ok, _} -> nil
        {:error, reason} -> {:error, "#{name}: emitted file is not valid TOML: #{inspect(reason)}"}
      end
    end)
  end

  defp refusal(findings), do: report("refused", findings, %{})

  defp report(verdict, findings, files) do
    %{
      "schema" => @report_schema,
      "verdict" => verdict,
      "blocking_severities" => Enum.map(@blocking, &Atom.to_string/1),
      "findings" => Enum.map(findings, &finding/1),
      "blocking" =>
        findings |> Enum.filter(&(&1.severity in @blocking)) |> Enum.map(& &1.id) |> Enum.sort(),
      "checks" =>
        if(verdict == "accepted",
          do: ["design.shape", "validation.no_blocking_finding", "security_scan.no_critical", "bundle.no_placeholder", "bundle.toml_decodes", "stack_lock.structure", "stack_lock.design_sha256"],
          else: []
        ),
      "files" =>
        files
        |> Enum.map(fn {name, bytes} -> %{"name" => name, "sha256" => sha256(bytes), "bytes" => byte_size(bytes)} end)
        |> Enum.sort_by(& &1["name"]),
      "not_checked" => @not_checked
    }
  end

  defp finding(f) do
    %{
      "id" => f.id,
      "severity" => Map.get(f, :scanner_severity, Atom.to_string(f.severity)),
      "blocks" => f.severity in @blocking,
      "message" => f.message,
      "hint" => Map.get(f, :hint, "")
    }
  end

  @doc "Serialise a report: sorted keys, one trailing newline."
  @spec encode_report(report()) :: String.t()
  def encode_report(report), do: Jason.encode!(sort(report)) <> "\n"

  defp sort(map) when is_map(map),
    do: map |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(fn {k, v} -> {k, sort(v)} end) |> Jason.OrderedObject.new()

  defp sort(list) when is_list(list), do: Enum.map(list, &sort/1)
  defp sort(other), do: other

  defp sha256(bytes), do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  defp design_name(design) do
    case get_in(design, ["metadata", "name"]) do
      name when is_binary(name) and name != "" -> name
      _ -> "stack"
    end
  end
end
