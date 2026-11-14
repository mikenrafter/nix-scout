{ nixpkgs, home-manager, flakelet, nixScout }:

let
  system = "x86_64-linux";
  lib = nixpkgs.lib;
  hostInputs = {
    inherit nixpkgs home-manager flakelet;
    nix-scout = nixScout;
    hostProbe = "from-host";
  };
  parent = "/tmp/nix-scout-adapter-host";
  # why: the two public constructors are what phoe-nix calls (hosts/void.nix
  #      uses nixosModule; hosts/slim-scout.nix uses nixosModuleWith). Going
  #      through them, not nixos-module.nix directly, is what proves the host
  #      inputs reach the module. `via` picks the entry point.
  scoutModule = via: exclude:
    if via == "nixosModule" then
      assert exclude == [ ];
      nixScout.nixosModule parent "scout-modules" hostInputs
    else
      nixScout.nixosModuleWith {
        inherit parent exclude;
        modulesRel = "scout-modules";
        inputs = hostInputs;
      };
  mkHostVia = via: exclude: lib.nixosSystem {
    inherit system;
    specialArgs.self = ./adapter-host;
    modules = [
      home-manager.nixosModules.home-manager
      (scoutModule via exclude)
      {
        system.stateVersion = "26.05";
        users.users.fixture = {
          isNormalUser = true;
          home = "/home/fixture";
        };
        home-manager.users.fixture = {
          home.stateVersion = "26.05";
        };
      }
    ];
  };
  mkHost = mkHostVia "nixosModuleWith";
  hostViaNixosModule = mkHostVia "nixosModule" [ ];
  host = mkHost [ ];
  excludedHost = mkHost [ "fixture" ];
  scoutPackage = lib.findFirst
    (package: package.name == "scout-home-manager-files")
    (throw "missing adapted Home Manager scout package")
    host.config.environment.systemPackages;
in
assert host.config.home-manager.users.fixture.home.sessionVariables.NIX_SCOUT_ADAPTER_HOST == "present";
assert host.config.environment.etc."fixture-support".text == "baseline";
assert host.config.environment.etc."fixture-host-input".text == "from-host";
assert host.config.systemd.services.fixture.enable == false;
assert host.config.services.flakelets.services ? fixture;
assert builtins.readFile "${scoutPackage}/home-files/.config/fixture/message" == "host-resolved";
assert lib.hasInfix "nix-scout-settings" host.config.system.activationScripts.nix-scout-settings.text;
assert lib.hasInfix "fixture.nix" host.config.system.activationScripts.nix-scout-settings.text;
assert !(excludedHost.config.services.flakelets.services ? fixture);
# nixosModule parent modulesRel inputs: exactly three curried args, and the same host.
assert builtins.isFunction (nixScout.nixosModule parent "scout-modules");
assert !(builtins.isFunction (nixScout.nixosModule parent "scout-modules" hostInputs));
assert hostViaNixosModule.config.services.flakelets.services ? fixture;
assert hostViaNixosModule.config.environment.etc."fixture-support".text == "baseline";
assert hostViaNixosModule.config.environment.etc."fixture-host-input".text == "from-host";
assert !(builtins.tryEval (mkHost [ "no-such-module" ]).config.services.flakelets.services).success;
nixpkgs.legacyPackages.${system}.writeText "nix-scout-host-module-pass" "pass\n"
