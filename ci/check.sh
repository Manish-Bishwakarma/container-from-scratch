#!/usr/bin/env bash
# CI smoke check. Needs no root, no rootfs and no network: it only proves that
# the built binary exists and that its usage handling is clean.
set -euo pipefail

BIN=./containers-from-scratch
ERR=$(mktemp)
trap 'rm -f "$ERR"' EXIT

echo "Checking the built containers-from-scratch binary."
test -x "$BIN"

# --help prints the usage text and exits 0.
"$BIN" --help | grep -q '^Usage:'
echo "ok: --help"

# Bad invocations print usage on stderr and exit 2, never a Go panic.
# ("child" without a command is rejected before it does anything.)
for args in "" "run" "child" "bogus"; do
  rc=0
  # shellcheck disable=SC2086
  "$BIN" $args >/dev/null 2>"$ERR" || rc=$?
  test "$rc" -eq 2
  grep -q '^Usage:' "$ERR"
  ! grep -q -e panic -e goroutine "$ERR"
  echo "ok: '${args:-<no arguments>}' -> usage, exit 2"
done

echo "No network access is needed for this project check."
