{ nixScout, parent, modulesRel, flakelet, inputs, exclude ? [ ] }:

# nix-scout host framework — PATH, profile, HM copy-activator, generation-aware clear.
# Scout payload modules live under ${parent}/${modulesRel} and are switched at runtime.
#
# Constructor: nixosModule parent modulesRel hostInputs
#          or: nixosModuleWith { parent; modulesRel; inputs; exclude ? [ ]; }
# `exclude` drops the named modules from this host's rebuild (packages, home
# files, baseline, flakelets). It is a constructor argument rather than an
# option because `imports` is computed from the module list and so cannot
# depend on `config`. The `nix-scout` CLI reads the live tree directly and
# still sees every module, so manual `nix-scout switch <name>` is unaffected.
# Runtime paths: /var/lib/nix-scout/paths (written on activation).
# Exposes pkgs.nix-scout via nixpkgs.overlays.default for scout-module flakes.
#
# Facets per scout-module:
#   packages.<system>.scout  — optional; installed into systemPackages on rebuild.
#   flakelets.<attr>         — optional; requires settings.nix; registered with flakelet.
#   baseline                 — optional; a NixOS module (function or attrset), imported
#                              directly into this module's own `imports`. Only takes
#                              effect via a real nixos-rebuild (this file's eval of
#                              scoutOutputs below) — `nix-scout switch` never builds or
#                              applies it. Because it's a real module import (not routed
#                              through switch), it CAN set arbitrary system-wide options.
# A module may export any subset of these facets.
# Missing settings.nix when flakelets is present is a hard eval error.
#
# Convention (enforced by `nix-scout new`, expected of every module):
#   outputs = { nixpkgs, ... }@inputs:
#     inputs.nix-scout.lib.mkScoutModule ./. inputs { scout; home; baseline; flakelet; }
# Empty facet sections keep only the denoting comment in generated scaffolds.
#
# module-mode: `scout`/`home`/`flakelet` facets cannot set system-wide NixOS options
# (use core config, or the `baseline` facet, for that).
#
# Pure-eval note: eval-time filesystem access (readDir, pathExists, import) uses
# `self` (the host flake's store path, received via specialArgs) so pure evaluation
# mode is satisfied.  The live WIP path (`parent`) is written to the runtime paths
# file and used for flakelet path: references so the CLI always sees the live tree.

{ config, lib, pkgs, self, ... }:

let
  evalModulesDir    = "${self}/${modulesRel}";
  runtimeModulesDir = "${parent}/${modulesRel}";
  scoutPkgs = pkgs.extend nixScout.overlays.default;
  nixScoutPkg = scoutPkgs.nix-scout;

  # Build the plugin against the same Nix the daemon/client loads (ABI).
  # Falls back to pkgs.nix.libs when the host package has no .libs split.
  nixScoutPlugin =
    let
      nixPkg = config.nix.package;
      nixCmd =
        if nixPkg ? libs && nixPkg.libs ? nix-cmd then nixPkg.libs.nix-cmd
        else if pkgs.nix ? libs && pkgs.nix.libs ? nix-cmd then pkgs.nix.libs.nix-cmd
        else throw "nix-scout: cannot find nix-cmd library for plugin build (need config.nix.package.libs.nix-cmd)";
    in
      pkgs.callPackage (nixScout + "/plugin/package.nix") {
        nix-cmd = nixCmd;
      };

  # hiPrio PATH `nix` that only intercepts `scout` (see bin/nix-wrap.sh).
  # Kept packaged but not installed while we verify whether RegisterCommand
  # alone works on Nix 2.36 (CppNix still resolves top-level subcommands
  # before initPlugins — see NixOS/nix#2597). Re-enable in systemPackages
  # if `nix scout` still fails after a plugin-only rebuild.
  nixScoutNixWrap = lib.hiPrio (pkgs.runCommand "nix-scout-nix-wrap" { } ''
    mkdir -p $out/bin
    cp ${nixScoutPkg}/bin/nix-wrap $out/bin/nix
  '');

  allScoutDirs = lib.filterAttrs (name: v:
    v == "directory" && builtins.pathExists (evalModulesDir + "/${name}/flake.nix")
  ) (builtins.readDir evalModulesDir);

  unknownExcludes = builtins.filter (name: !(allScoutDirs ? ${name})) exclude;

  scoutDirs =
    if unknownExcludes != [ ] then
      throw "nix-scout: exclude names modules not found in ${modulesRel}: ${lib.concatStringsSep ", " unknownExcludes}"
    else
      removeAttrs allScoutDirs exclude;

  # Every input a module's flake.nix declares must have a corresponding node
  # in its own committed flake.lock (see lib/update-module.sh / `nix-scout
  # update` — a module's lock is a straight copy of the host's own
  # flake.lock, kept in sync by `sync_lock_from_parent`; `nix-scout switch`
  # also runs it automatically). A module gaining a new declared input the
  # host itself doesn't also declare (so the copy can't cover it) is a real
  # authoring bug: flakelet's own bare `path:` evaluation of the module
  # (which never goes through this nixosModule's input-threading, and has
  # no write access to the module tree — see flakelet-access.sh) will hit a
  # hard, confusing failure trying to add the missing node itself. Catch it
  # here instead, at rebuild eval-time, with a message that names the
  # module and points at the fix.
  moduleMissingInputs = lib.filterAttrs (_: missing: missing != []) (
    lib.mapAttrs (name: _:
      let
        m = import (evalModulesDir + "/${name}/flake.nix");
        declared = builtins.attrNames (m.inputs or {});
        lockFile = evalModulesDir + "/${name}/flake.lock";
        lockedRootInputs =
          if builtins.pathExists lockFile
          then (builtins.fromJSON (builtins.readFile lockFile)).nodes.root.inputs or {}
          else {};
      in
        builtins.filter (i: !(lockedRootInputs ? ${i})) declared
    ) scoutDirs
  );

  # There is no dummy/placeholder lock scheme anymore — a module's lock is
  # always meant to be a straight copy of the host's own flake.lock (see
  # lib/update-module.sh). Any leftover sentinel content (from an
  # old-style scaffold, or manual tampering) is unconditionally wrong now:
  # flakelet evaluates a registered module directly against its own
  # committed lock with no override beyond its own injected pkgs argument,
  # and after every successful build unconditionally runs `nix flake
  # archive` to gc-root the flake source *and all its inputs* for offline
  # re-evaluation (flakelet-core's `manager.rs`, `flake_roots`), which
  # eagerly fetches every node in the lock graph regardless of whether
  # anything actually dereferences its content — confirmed against a real
  # build's `--show-trace` and a live `nix flake archive` run.
  moduleDummyNodes = lib.filterAttrs (_: dummy: dummy != []) (
    lib.mapAttrs (name: _:
      let
        lockFile = evalModulesDir + "/${name}/flake.lock";
        nodes =
          if builtins.pathExists lockFile
          then (builtins.fromJSON (builtins.readFile lockFile)).nodes or {}
          else {};
      in
        lib.attrNames (lib.filterAttrs (nodeName: node:
          nodeName != "root" && (node.locked.owner or null) == "nix-scout_not-real-lockfile"
        ) nodes)
    ) scoutDirs
  );

  # Evaluate each scout-module's flake outputs (systemRebuild=true context).
  #
  # `inputs` is the parent flake's own full, already-resolved `inputs` attrset
  # (threaded through from the nixosModule constructor), merged with
  # `nix-scout`/`systemRebuild` markers. This is deliberately the *same* value
  # a module's own declared inputs would resolve to via a real `nix build`
  # against a parent-lock-derived flake.lock (see materialize-module.sh) —
  # any top-level parent input (nixpkgs, llm-agents, nix-scout, ...) is
  # available here by name with no per-module opt-in, so eval-time
  # (nixos-rebuild) and switch-time (`nix-scout switch`) resolve identically
  # for anything the module actually declares.
  #
  # `inputs ? nix-scout` is what a scout-module's outputs function should use
  # to distinguish this call (or a real `nix build` against a module that
  # declares `inputs.nix-scout`) from flakelet's own runtime evaluation,
  # which never provides `nix-scout` — see the module-authoring convention
  # documented in scout-modules/*/flake.nix.
  scoutOutputs =
    if moduleMissingInputs != {} || moduleDummyNodes != {}
    then throw (
      "nix-scout: scout-module flake.lock out of sync with the host's:\n"
      + lib.concatStrings (lib.mapAttrsToList (name: missing:
          "  ${name}: missing ${lib.concatStringsSep ", " missing} in flake.lock"
          + " — run `nix-scout update ${name}` (or `nix-scout update all`) and rebuild\n"
        ) moduleMissingInputs)
      + lib.concatStrings (lib.mapAttrsToList (name: dummy:
          "  ${name}: leftover dummy/placeholder content for ${lib.concatStringsSep ", " dummy} in flake.lock"
          + " — a module's lock should mirror the host's, not a placeholder;"
          + " run `nix-scout update ${name}` (or `nix-scout update all`) and rebuild\n"
        ) moduleDummyNodes)
    )
    else lib.mapAttrs (name: _:
      let
        m = import (evalModulesDir + "/${name}/flake.nix");
      in
        m.outputs (inputs // {
          # Let helper-based scout modules reuse the host's already-imported
          # package set. Modules evaluated outside this path simply omit it
          # and keep their historical local nixpkgs import fallback.
          inherit pkgs;
          system = pkgs.stdenv.hostPlatform.system;
          nix-scout = nixScout;
          systemRebuild = true;
          scoutContext = {
            version = 1;
            mode = "rebuild";
            systemRebuild = true;
            settings = moduleSettings.${name}.settings or { };
          };
        })
    ) scoutDirs;

  # Modules exporting `baseline` — a NixOS module, imported directly so it can set
  # arbitrary system-wide options. Only takes effect via nixos-rebuild (this eval);
  # `nix-scout switch` never builds or applies `baseline` at all.
  baselineModules = lib.mapAttrsToList (_: out: out.baseline) (
    lib.filterAttrs (_: out: out ? baseline) scoutOutputs
  );

  # Home Manager baselines keep the non-file configuration produced by an
  # adapted Home Manager module. The adapter disables only the home.file
  # entries it exported through packages.<system>.scout.
  homeBaselineModules = lib.mapAttrsToList (_: out: out.homeBaseline) (
    lib.filterAttrs (_: out: out ? homeBaseline) scoutOutputs
  );

  # Evaluate each module's existing settings.nix once against the real host
  # configuration. Flakelet consumes this same Nix source directly. The
  # rendered Nix values below let a later standalone scout build use the
  # matching Home Manager overrides through scout-context.nix.
  moduleSettings = lib.mapAttrs
    (name: _:
      let
        settingsFile = evalModulesDir + "/${name}/settings.nix";
        raw = if builtins.pathExists settingsFile then import settingsFile else { };
      in
      if builtins.pathExists settingsFile
      then if builtins.isFunction raw
      then raw { inherit config lib pkgs; }
      else raw
      else { }
    )
    scoutDirs;

  # Persist the settings as Nix. Convert derivations and paths to their string
  # forms first so the saved expression does not depend on evaluator objects.
  settingsToNixValue = value:
    if lib.isDerivation value || builtins.isPath value then toString value
    else if builtins.isAttrs value then lib.mapAttrs (_: settingsToNixValue) value
    else if builtins.isList value then map settingsToNixValue value
    else value;

  resolvedSettingsFiles = lib.mapAttrs
    (name: meta:
      pkgs.writeText "nix-scout-settings-${name}.nix"
        (lib.generators.toPretty { } (settingsToNixValue (meta.settings or { })))
    )
    moduleSettings;

  # Modules exposing packages.<system>.scout — prebuilt into systemPackages
  # below, and (when the derivation carries a home-files/ subdirectory)
  # copied into every normal user's $HOME on each rebuild via
  # nix-scout-home-files below, the same way `nix-scout switch <name>`
  # applies the `home` facet by hand.
  scoutPackageModules = lib.filterAttrs (_: out:
    (out ? packages)
    && (out.packages ? ${pkgs.system})
    && (out.packages.${pkgs.system} ? scout)
  ) scoutOutputs;

  prebuiltModules = lib.mapAttrsToList (_: out: out.packages.${pkgs.system}.scout) scoutPackageModules;

  # name kept alongside the store path so nix-scout-home-files can pass it
  # through to apply-hm.sh for its log line, same as `nix-scout switch` does.
  homeFilesModules = lib.mapAttrsToList (name: out: {
    inherit name;
    store = out.packages.${pkgs.system}.scout;
  }) scoutPackageModules;

  # Import settings.nix for each module that exports flakelets and build the
  # services.flakelets.services attrset.  Missing settings.nix is a hard error.
  flakeletServices = lib.foldlAttrs
    (acc: name: out:
      if !(out ? flakelets) then acc
      else
        let
          settingsFile = evalModulesDir + "/${name}/settings.nix";
          meta =
            if builtins.pathExists settingsFile
            then moduleSettings.${name}
            else throw "nix-scout: scout-module '${name}' exports flakelets but has no settings.nix — add settings.nix with { enable, output?, settings, autoUpdate? }";
        in
        acc // lib.optionalAttrs meta.enable {
          ${name} = {
            flake = "path:${runtimeModulesDir}/${name}";
            output = meta.output or "flakelets.default";
            settings = meta.settings or { };
          } // lib.optionalAttrs (meta ? autoUpdate) {
            autoUpdate = meta.autoUpdate;
          };
        }
    )
    { }
    scoutOutputs;

  normalUserNames = lib.attrNames (lib.filterAttrs (_: u: u.isNormalUser) config.users.users);

  scoutProfile = name: "/nix/var/nix/profiles/per-user/${name}/nix-scout";
  scoutBin = name: "${scoutProfile name}/bin";
  scoutShare = name: "${scoutProfile name}/share";
  scoutMan = name: "${scoutProfile name}/share/man";
in
{
  _file = toString ./nixos-module.nix;

  imports = [ flakelet.nixosModules.flakelet ] ++ baselineModules;

  nixpkgs.overlays = [ nixScout.overlays.default ];

  # Login shells rebuild PATH from /etc/profile and never read the Home Manager
  # session path, so a scout tool lost to its older prebuilt copy in the system
  # profile (2026-12-22: `bash -lc` in a T3 Codex child ran the system `tq`).
  # Put the user's scout profile first for every login shell.
  environment.extraInit = lib.mkAfter ''
    if [ -n "''${USER:-}" ] && [ -d "/nix/var/nix/profiles/per-user/''$USER/nix-scout/bin" ]; then
      export PATH="/nix/var/nix/profiles/per-user/''$USER/nix-scout/bin:$PATH"
    fi
  '';

  # RegisterCommand shim (help + NIX_GET_COMPLETIONS). Append so we do not
  # clobber other plugins (e.g. nix-tarmac).
  nix.settings.plugin-files = lib.mkAfter [
    "${nixScoutPlugin}/lib/nix/plugins/nix-scout.so"
  ];

  environment.systemPackages = prebuiltModules ++ [
    nixScoutPkg
    # nixScoutNixWrap  # disabled: plugin-only experiment (see definition above)
  ];

  services.flakelets = {
    enable = true;
    services = flakeletServices;
  };

  home-manager.sharedModules = lib.mkBefore ([
    ({ config, lib, ... }:
      let
        # Per-file removal policies for files hm-activate-files.sh copied into
        # $HOME, serialized once at eval time and handed to the activation
        # script as a store path (no shell-quoting pitfalls). See
        # lib/scout-lib.sh for the policy semantics.
        hmHomeFilePoliciesFile = pkgs.writeText "nix-scout-hm-home-file-policies"
          (builtins.toJSON config.nix-scout.homeFilePolicies);
      in {
        # Removal policy per home file, keyed by the file's path relative to
        # $HOME (e.g. ".config/app/settings.conf"), applied by
        # hm-activate-files.sh when the file disappears from the new
        # generation:
        #   remove (default)  delete it
        #   keep              never delete it
        #   keep-if-modified  delete only if it still matches the copy the
        #                     previous activation wrote; keep it if edited
        #   inform            never delete; report it is no longer managed
        options.nix-scout.homeFilePolicies = lib.mkOption {
          type = lib.types.attrsOf (lib.types.enum [
            "remove" "keep" "keep-if-modified" "inform"
          ]);
          default = { };
          description = ''
            Removal policy per home file copied into $HOME by nix-scout's
            Home Manager activator, applied when the file vanishes from the
            generation. Only the rebuild activation deletes; nix-scout switch
            never does.
          '';
        };

        config = {
          home.sessionPath = [ (scoutBin config.home.username) ];
          home.sessionVariables = {
            # "$VAR" is fine in "..." — Nix only interpolates ${...}. Use \${VAR} for braces.
            XDG_DATA_DIRS = "${scoutShare config.home.username}:$XDG_DATA_DIRS";
            MANPATH = "${scoutMan config.home.username}:$MANPATH";
          };
          programs.fish.interactiveShellInit = lib.mkAfter ''
            fish_add_path -m ${scoutBin config.home.username}
          '';
          programs.bash.initExtra = lib.mkAfter ''
            [[ -f "''${XDG_CONFIG_HOME:-''$HOME/.config}/bash/nix-scout.bash" ]] && \
              source "''${XDG_CONFIG_HOME:-''$HOME/.config}/bash/nix-scout.bash"
          '';
          programs.zsh.initExtra = lib.mkAfter ''
            [[ -f "''${XDG_CONFIG_HOME:-''$HOME/.config}/zsh/nix-scout.zsh" ]] && \
              source "''${XDG_CONFIG_HOME:-''$HOME/.config}/zsh/nix-scout.zsh"
          '';

          home.activation.checkLinkTargets = lib.mkForce (
            lib.hm.dag.entryBefore [ "writeBoundary" ] ''
              :
            ''
          );

          home.activation.linkGeneration = lib.mkForce (
            lib.hm.dag.entryAfter [ "writeBoundary" ] ''
              ${pkgs.coreutils}/bin/env \
                "newGenPath=$newGenPath" \
                "oldGenPath=''${oldGenPath:-}" \
                "NIX_SCOUT_HM_POLICIES_FILE=${hmHomeFilePoliciesFile}" \
                ${lib.getExe pkgs.bash} ${nixScoutPkg}/lib/hm-activate-files.sh
            ''
          );
        };
    })
  ] ++ homeBaselineModules);

  system.activationScripts.nix-scout-config = {
    text = ''
      install -d -m755 /var/lib/nix-scout
      cat > /var/lib/nix-scout/paths <<EOF
      NIX_SCOUT_PARENT=${parent}
      NIX_SCOUT_MODULES=${runtimeModulesDir}
      EOF
      chmod 644 /var/lib/nix-scout/paths
    '';
  };

  system.activationScripts.nix-scout-settings = {
    text = ''
      install -d -m755 /var/lib/nix-scout/settings
      find /var/lib/nix-scout/settings -mindepth 1 -maxdepth 1 -type f -name '*.nix' -delete
      ${lib.concatStrings (lib.mapAttrsToList (name: file: ''
        install -m644 ${file} /var/lib/nix-scout/settings/${name}.nix
      '') resolvedSettingsFiles)}
    '';
    deps = [ "nix-scout-config" ];
  };

  # The `home` facet used to only land on disk via an explicit
  # `nix-scout switch <name>` — a full `nixos-rebuild switch` prebuilt the
  # package (above) but never copied its home-files/ tree into $HOME, so a
  # module's binary could be on PATH while its config was silently missing.
  # Run apply-hm.sh (the same script `switch` uses) for every scout module,
  # for every normal user, on each rebuild — via runuser so files land owned
  # by that user, not root. Modules without home-files/ cheaply no-op except
  # for the vanished-file sweep, so a module that drops the facet still gets
  # its previously applied files cleaned per policy. NIX_SCOUT_ACTIVATION=1
  # is what permits deletion — a plain `nix-scout switch` run never deletes;
  # XDG_STATE_HOME is pinned to the user's home because runuser inherits
  # root's environment and the manifest/diff state must land in *their* state
  # dir. Non-fatal per module/user so one broken module can't fail the rebuild.
  system.activationScripts.nix-scout-home-files = {
    text = lib.concatMapStrings (user:
      let home = config.users.users.${user}.home; in
      lib.concatMapStrings (m: ''
        ${pkgs.util-linux}/bin/runuser -u ${lib.escapeShellArg user} -- \
          ${pkgs.coreutils}/bin/env HOME=${lib.escapeShellArg home} \
            NIX_SCOUT_ACTIVATION=1 \
            XDG_STATE_HOME=${lib.escapeShellArg "${home}/.local/state"} \
            ${lib.getExe pkgs.bash} ${nixScoutPkg}/lib/apply-hm.sh \
              ${lib.escapeShellArg m.store} ${lib.escapeShellArg m.name} \
        || echo "nix-scout: home-files apply failed for ${m.name} (user ${user})" >&2
      '') homeFilesModules
    ) normalUserNames;
    deps = [ "users" ];
  };

  system.activationScripts.nix-scout-dirs = {
    text = lib.concatMapStrings (user: ''
      install -d -o "${user}" -g root -m755 \
        "/nix/var/nix/gcroots/per-user/${user}/nix-scout" \
        "/nix/var/nix/profiles/per-user/${user}"
    '') normalUserNames;
    deps = [ "users" "nix-scout-config" ];
  };

  system.activationScripts.nix-scout-clear = {
    text = lib.concatMapStrings (user: ''
      # Activation runs during boot as well as nixos-rebuild. A switch clears
      # immediately; a boot activation clears only once for this generation.
      # This lets `nixos-rebuild boot` defer the clear until the actual boot,
      # while preventing subsequent boots of the same generation from doing it
      # again.
      clear_marker="/var/lib/nix-scout/clear/${user}"
      if [[ "''${NIXOS_ACTION:-switch}" != "boot" \
        || ! -f "$clear_marker" \
        || "$(cat "$clear_marker")" != "$systemConfig" ]]; then
        scout_profile="/nix/var/nix/profiles/per-user/${user}/nix-scout"
        scout_gcroots="/nix/var/nix/gcroots/per-user/${user}/nix-scout"

        if [[ -e "$scout_profile" ]]; then
          ${pkgs.nix}/bin/nix-env -p "$scout_profile" --uninstall '.*' 2>/dev/null || true
          rm -f "$scout_profile" "$scout_profile-"* 2>/dev/null || true
        fi

        if [[ -d "$scout_gcroots" ]]; then
          find "$scout_gcroots" -mindepth 1 -delete 2>/dev/null || true
        fi

        install -d -m755 /var/lib/nix-scout/clear
        printf '%s\n' "$systemConfig" > "$clear_marker"
        chmod 644 "$clear_marker"
      fi
    '') normalUserNames;
    deps = [ "users" "nix-scout-dirs" ];
  };

  # flakelet's own eval_user is permission-walled (setuid/setgid, no
  # initgroups — see flakelet-access.sh) from writing a path: module's own
  # flake.lock. That's fine for modules with no declared inputs, but a
  # module that gains real inputs needs its lock kept current some other
  # way, or flakelet's own scheduled `update` (when a module opts into
  # autoUpdate) hits the exact wall it's structurally unable to cross and
  # fails every time it fires. `nix-scout update` is a straight copy from
  # the host's own already-resolved flake.lock, not an independent
  # re-resolution — running it here doesn't undermine flakelet's sandboxing,
  # it just keeps the copy current without a manual step. Runs as whoever
  # owns the parent repo so the rewritten locks keep that ownership; skips
  # cleanly if that can't be determined. Non-fatal per rebuild: a module
  # still out of sync after this hits the moduleMissingInputs/
  # moduleDummyNodes eval-time error above on the *next* rebuild, same as
  # if this script didn't exist at all.
  #
  # Activation PATH is minimal: do not rely on `#!/usr/bin/env bash` or on
  # getent living in coreutils (it doesn't — pkgs.getent). Invoke bash and
  # getent by absolute store path, and pass a PATH that covers nix-scout's
  # own runtime needs (nix, coreutils, …).
  system.activationScripts.nix-scout-update-locks = {
    text = ''
      parent_owner="$(${pkgs.coreutils}/bin/stat -c '%U' ${lib.escapeShellArg parent} 2>/dev/null || true)"
      if [[ -n "$parent_owner" && "$parent_owner" != "root" ]]; then
        parent_home="$(${pkgs.getent}/bin/getent passwd "$parent_owner" | ${pkgs.coreutils}/bin/cut -d: -f6)"
        ${pkgs.util-linux}/bin/runuser -u "$parent_owner" -- \
          ${pkgs.coreutils}/bin/env \
            HOME="$parent_home" \
            PATH="${lib.makeBinPath [
              pkgs.bash
              pkgs.coreutils
              pkgs.findutils
              pkgs.gnugrep
              pkgs.nix
            ]}" \
            ${pkgs.bash}/bin/bash ${nixScoutPkg}/bin/nix-scout update all \
        || echo "nix-scout: update all failed (non-fatal)" >&2
      fi
    '';
    deps = [ "users" "nix-scout-config" ];
  };

  # Flakelet evaluates path: flakes as eval_user via setuid/setgid without
  # initgroups — supplementary groups (e.g. users) are ineffective. Walk the
  # modules tree and grant other-x / other-rx so primary-gid-only credentials
  # can reach every registered flakelet module.
  system.activationScripts.nix-scout-flakelet-access = {
    text = ''
      ${pkgs.bash}/bin/bash ${nixScoutPkg}/lib/flakelet-access.sh grant \
        ${lib.escapeShellArg runtimeModulesDir} \
        ${lib.escapeShellArgs (lib.attrNames flakeletServices)}
    '';
    deps = [ "users" "nix-scout-config" ];
  };
}
