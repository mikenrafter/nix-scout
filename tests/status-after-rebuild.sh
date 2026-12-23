#!/usr/bin/env bash
# `nix-scout status` explains an empty scout profile right after a rebuild:
# the rebuild folds scout modules into the system and its activation clears
# the profile on purpose, so "(none)" alone reads like lost installs.
set -euo pipefail

# shellcheck source=_lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_lib.sh"

echo "== status after a rebuild =="

scout_isolate
cleanup() { "$RM" -rf "$WORKDIR"; }
trap cleanup EXIT

BIN="$(resolve_nix_scout)"
SYSTEM="$WORKDIR/system-gen-2"
"$MKDIR" -p "$SYSTEM" "$WORKDIR/sys"
ln -s "$SYSTEM" "$WORKDIR/sys/current-system"
MARKER="$WORKDIR/clear-marker"

status() {
  run_capture env \
    HOME="$HOME" \
    NIX_SCOUT_PATHS_FILE="$NIX_SCOUT_PATHS_FILE" \
    NIX_SCOUT_PROFILE="$NIX_SCOUT_PROFILE" \
    NIX_SCOUT_GCROOTS="$NIX_SCOUT_GCROOTS" \
    NIX_SCOUT_CLEAR_MARKER="$MARKER" \
    NIX_SCOUT_CURRENT_SYSTEM="$WORKDIR/sys/current-system" \
    "$BIN" status
  STATUS_TEXT="$CAPTURED_OUT$CAPTURED_ERR"
}

echo "-- marker names the running system: explain the empty profile --"
printf '%s\n' "$SYSTEM" >"$MARKER"
status
if [[ "$CAPTURED_RC" -eq 0 && "$STATUS_TEXT" == *"(none)"* \
  && "$STATUS_TEXT" == *"cleared the scout profile on purpose"* \
  && "$STATUS_TEXT" == *"$SYSTEM"* ]]; then
  pass "status says the rebuild cleared the profile on purpose"
else
  fail "status should explain the post-rebuild clear; out=$(printf %q "$STATUS_TEXT")"
fi

echo "-- marker from an older system: no explanation --"
printf '%s\n' "$WORKDIR/system-gen-1" >"$MARKER"
status
if [[ "$STATUS_TEXT" == *"(none)"* && "$STATUS_TEXT" != *"on purpose"* ]]; then
  pass "status stays quiet when the clear belongs to another generation"
else
  fail "status must not blame a rebuild that is not running; out=$(printf %q "$STATUS_TEXT")"
fi

echo "-- a scout is active: no explanation --"
printf '%s\n' "$SYSTEM" >"$MARKER"
"$MKDIR" -p "$WORKDIR/payload"
ln -s "$WORKDIR/payload" "$NIX_SCOUT_GCROOTS/probe"
status
if [[ "$STATUS_TEXT" == *"probe"* && "$STATUS_TEXT" != *"on purpose"* ]]; then
  pass "status lists the active scout and says nothing about a clear"
else
  fail "status with an active scout must not print the clear note; out=$(printf %q "$STATUS_TEXT")"
fi
