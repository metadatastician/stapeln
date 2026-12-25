# SPDX-License-Identifier: MPL-2.0
defmodule Mix.Tasks.Stapeln.Compile do
  @moduledoc """
  The consumer contract, from the command line.

      mix stapeln.compile --design path/to/stapeln.design.json --out out/bundle \\
        --author "A" --email "a@example.com" --license MPL-2.0 --owner acme

  Accepted: writes the eleven bundle files and `stapeln.report.json` to `--out`
  and exits 0. Refused: writes **only** `stapeln.report.json`, prints each
  blocking finding and exits 1. See `Stapeln.Contract`.

  `--report-only` runs the gate and writes the report without the bundle.
  """

  @shortdoc "Compile a design to a gated bundle plus a verification report"

  use Mix.Task

  alias Stapeln.Contract

  @switches [
    design: :string,
    out: :string,
    name: :string,
    author: :string,
    email: :string,
    license: :string,
    owner: :string,
    version: :string,
    repo: :string,
    forge: :string,
    registry: :string,
    generated: :string,
    report_only: :boolean
  ]

  @impl Mix.Task
  def run(argv) do
    {opts, _rest, invalid} = OptionParser.parse(argv, strict: @switches)

    unless invalid == [] do
      Mix.raise("unrecognised option(s): #{inspect(Enum.map(invalid, &elem(&1, 0)))}")
    end

    design_path = Keyword.get(opts, :design) || Mix.raise("--design DESIGN.json is required")
    out = Keyword.get(opts, :out) || Mix.raise("--out DIR is required")

    Mix.Task.run("app.config")
    {:ok, _} = Application.ensure_all_started(:jason)
    {:ok, _} = Application.ensure_all_started(:toml)

    design =
      case File.read(design_path) do
        {:ok, bytes} ->
          case Jason.decode(bytes) do
            {:ok, decoded} -> decoded
            {:error, error} -> Mix.raise("#{design_path}: #{Exception.message(error)}")
          end

        {:error, reason} ->
          Mix.raise("cannot read #{design_path}: #{:file.format_error(reason)}")
      end

    case Contract.compile(design, opts) do
      {:ok, files, report} ->
        File.mkdir_p!(out)

        unless Keyword.get(opts, :report_only, false) do
          Enum.each(files, fn {name, contents} -> File.write!(Path.join(out, name), contents) end)
        end

        write_report(out, report)
        Mix.shell().info("accepted: #{map_size(files)} files, report at #{Path.join(out, Contract.report_file())}")

      {:refused, report} ->
        File.mkdir_p!(out)
        write_report(out, report)

        for f <- report["findings"], f["id"] in report["blocking"] do
          Mix.shell().error("refused: [#{f["severity"]}] #{f["id"]}: #{f["message"]}")
        end

        Mix.raise("#{design_path}: refused, no bundle written")

      {:error, reason} ->
        Mix.raise(reason)
    end
  end

  defp write_report(out, report) do
    File.write!(Path.join(out, Contract.report_file()), Contract.encode_report(report))
  end
end
