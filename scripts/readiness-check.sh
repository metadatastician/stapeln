#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0

set -u

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS_COUNT=0
FAIL_COUNT=0

run_gate() {
  local gate_name="$1"
  shift
  echo
  echo "== Gate: ${gate_name}"
  if "$@"; then
    echo "PASS: ${gate_name}"
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    echo "FAIL: ${gate_name}"
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
}

gate_repo_clean() {
  cd "${ROOT_DIR}" || return 1
  local untracked
  untracked="$(git ls-files --others --exclude-standard)"
  git diff --quiet &&
    git diff --cached --quiet &&
    [[ -z "${untracked}" ]]
}

gate_rescript_locks_untracked() {
  cd "${ROOT_DIR}" || return 1
  ! git ls-files | grep -q 'rescript.lock$'
}

gate_deno_tests() {
  # frontend/tests and one unit test import the compiled frontend, which needs
  # its runtime package installed.
  (cd "${ROOT_DIR}/frontend" && deno install --frozen) || return 1
  cd "${ROOT_DIR}" || return 1
  deno test --allow-all --node-modules-dir=manual tests frontend/tests
}

gate_frontend_build() {
  # ReScript rewrites tracked files under lib/ and src/, so build a copy and
  # leave the working tree as it was.
  local copy rc
  copy="$(mktemp -d)" || return 1
  (cd "${ROOT_DIR}/frontend" && deno install --frozen) &&
    cp -r "${ROOT_DIR}/frontend/." "${copy}/" &&
    (cd "${copy}" && timeout 300s deno run --frozen -A npm:rescript build)
  rc=$?
  rm -rf "${copy}"
  return "${rc}"
}

gate_backend_tests() {
  cd "${ROOT_DIR}/backend" || return 1
  MIX_OS_CONCURRENCY_LOCK=0 mix deps.get >/dev/null &&
    MIX_OS_CONCURRENCY_LOCK=0 mix test
}

gate_zig_tests() {
  (cd "${ROOT_DIR}/ffi/zig" && zig build install test) &&
    (cd "${ROOT_DIR}/dom-mounter/ffi/zig" && zig build install test)
}

echo "stapeln readiness checks"
echo "root: ${ROOT_DIR}"

run_gate "Repo clean (tracked + untracked)" gate_repo_clean
run_gate "ReScript lockfiles not tracked" gate_rescript_locks_untracked
run_gate "Deno tests" gate_deno_tests
run_gate "Frontend ReScript build" gate_frontend_build
run_gate "Backend Mix tests" gate_backend_tests
run_gate "Zig FFI tests" gate_zig_tests

echo
echo "== Summary"
echo "Passed: ${PASS_COUNT}"
echo "Failed: ${FAIL_COUNT}"

if [[ "${FAIL_COUNT}" -ne 0 ]]; then
  exit 1
fi

exit 0
