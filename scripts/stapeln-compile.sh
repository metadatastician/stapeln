#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# stapeln-compile.sh: the consumer contract, callable from any repository.
#
#   stapeln-compile.sh --design PATH/stapeln.design.json --out DIR \
#       --author NAME --email ADDR --license SPDX --owner OWNER [--name NAME]
#
# Exit 0: DIR holds the eleven bundle files and stapeln.report.json.
# Exit 1: refused or failed; DIR holds at most stapeln.report.json.
# Relative --design and --out are resolved against the caller's directory.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
backend="$here/../backend"
caller="$PWD"

command -v mix >/dev/null 2>&1 || { echo "stapeln-compile: mix (Elixir >= 1.15) not found on PATH" >&2; exit 1; }

args=()
while [ "$#" -gt 0 ]; do
    case "$1" in
        --design|--out)
            [ "$#" -ge 2 ] || { echo "stapeln-compile: $1 needs a value" >&2; exit 1; }
            case "$2" in
                /*) args+=("$1" "$2") ;;
                *)  args+=("$1" "$caller/$2") ;;
            esac
            shift 2 ;;
        *) args+=("$1"); shift ;;
    esac
done

cd "$backend"
[ -d deps ] || mix deps.get >&2
exec mix stapeln.compile "${args[@]}"
