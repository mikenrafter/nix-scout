---
name: nix-scout
description: >-
  Use before running nix-scout (update, switch, build, status, clear), when
  installing or activating a scout module, when a tool from a scout module is
  missing from PATH or still resolves to /run/current-system, or when deciding
  how a change to a flake input reaches a scout module.
---

# nix-scout

nix-scout builds and applies one scout module at a time without a full
`nixos-rebuild`. A scout module is a small flake under the host flake's
modules directory. This skill ships with nix-scout, so it describes the
installed version; if `nix-scout --help` disagrees with it, trust the help and
read the script.

## Where it looks

`/var/lib/nix-scout/paths` (written by the NixOS module) sets
`NIX_SCOUT_PARENT`, the host flake checkout, and `NIX_SCOUT_MODULES`, its
modules directory. Every command works from those paths, whatever directory
you run it in.

## Install or refresh a module

1. Change the input in the host flake: `nix flake update <input>` in
   `NIX_SCOUT_PARENT`. The host's `flake.lock` is the only lock that counts.
2. `nix-scout update <module...>` copies the host's lock into each module's
   `flake.lock`, pruned to the inputs that module uses. It also points shared
   input URLs at the host's source. Stage those lock files with the host's.
3. `nix-scout switch <module...>` re-syncs the lock, builds the module in a
   temporary copy stamped with the host's lock, and applies it: packages go
   into the per-user scout profile, `home-files/` into `$HOME`, flakelet
   services are registered.
4. Check: `nix-scout status`, and `readlink -f "$(command -v <tool>)"` for a
   tool the module provides.

`switch` installs each named module with `nix-env -i` into the scout profile.
That adds or replaces that module's package and leaves every other installed
module in place, so name only the modules you changed. Sudo is needed only
when the profile directory is not writable or a flakelet service must be
registered.

## Do not

- Do not pass `--override-input` to `switch` to reach an unpublished change.
  The build would no longer match the host's lock, and the next plain
  `update` or `switch` silently puts the locked version back. To try a local
  checkout, point the host input at `path:/absolute/checkout`, run
  `nix-scout update`, switch, then restore the real input and update again.
- Do not run `nix-scout clear` to refresh one module. It removes the whole
  scout profile, its gc-roots and the shell snippets; afterwards switch every
  module you still want.
- A tool resolving to `/run/current-system` is not a reason to rebuild the
  system. It means its scout module is not active: switch that module.

`nix-scout build <module>` builds without applying, for a check before a
switch. `nix-scout list` shows the modules and their facets.
