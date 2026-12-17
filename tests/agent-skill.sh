#!/usr/bin/env bash
# Agent skill contract: the shipped skill names only subcommands the nix-scout dispatch handles.
set -euo pipefail

# shellcheck source=_lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_lib.sh"

echo "== nix-scout agent skill =="

ROOT="${NIX_SCOUT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
SKILL="$ROOT/skills/nix-scout/SKILL.md"
CLI="$ROOT/bin/nix-scout"

if grep -qx 'name: nix-scout' "$SKILL"; then
  pass "skill frontmatter names nix-scout"
else
  fail "skills/nix-scout/SKILL.md frontmatter must say 'name: nix-scout'"
fi

known="$(sed -n '/^case "${1:-}" in/,/^esac/p' "$CLI" | grep -oE '^  [a-z-]+\)' | tr -d ' )' | sort -u)"
if [[ -z "$known" ]]; then
  fail "could not read the subcommand dispatch in bin/nix-scout"
fi
used="$(grep -oE '`nix-scout [a-z]+' "$SKILL" | awk '{print $2}' | sort -u)"
if [[ -z "$used" ]]; then
  fail "skill names no nix-scout subcommand"
fi
for cmd in $used; do
  if grep -qx "$cmd" <<<"$known"; then
    pass "skill subcommand '$cmd' exists"
  else
    fail "skill names 'nix-scout $cmd', which bin/nix-scout does not dispatch"
  fi
done

finish_suite
