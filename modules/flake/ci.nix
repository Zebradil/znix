{ inputs, ... }:
{
  flake.checks = {
    # Hosts with HomeManager need switching off useWritableLinks,
    # because there's no source repository in CI sandbox environment set correctly.

    # Standalone home entrypoints (`home-manager switch .#<key>`) build their
    # own pkgs, so their closures differ from the integrated home inside the
    # system toplevels above and must be built/pushed separately.

    x86_64-linux = {
      tuxedo-build =
        (inputs.self.nixosConfigurations.tuxedo.extendModules {
          modules = [ { home-manager.sharedModules = [ { znix.useWritableLinks = false; } ]; } ];
        }).config.system.build.toplevel;

      zebradil-tuxedo-home-build = inputs.self.homeConfigurations."zebradil@tuxedo".activationPackage;

      junior-build = inputs.self.nixosConfigurations.junior.config.system.build.toplevel;

      daddy-build = inputs.self.nixosConfigurations.daddy.config.system.build.toplevel;

      # Not only a build check: lenovo's pull-upgrade timer substitutes this
      # toplevel, found through kasha's latest alias for this attr.
      lenovo-build = inputs.self.nixosConfigurations.lenovo.config.system.build.toplevel;

      pull-upgrade-script =
        let
          inherit (inputs.self.nixosConfigurations.lenovo) config pkgs;
        in
        pkgs.runCommand "pull-upgrade-script-test"
          {
            nativeBuildInputs = with pkgs; [
              gnugrep
              gnused
              jq
            ];
          }
          ''
            bash ${../nixos/pull-upgrade-test.sh} ${config.systemd.services.pull-upgrade.serviceConfig.ExecStart}
            touch $out
          '';

      drbd-synced-hook =
        let
          inherit (inputs.self.nixosConfigurations.junior) pkgs;
          inherit (inputs.self.scryRollout.x86_64-linux.groups.k3s) hooks;
          hook =
            name:
            pkgs.lib.findFirst (pkgs.lib.hasSuffix "/bin/${name}") (throw "${name} hook not found") (
              hooks.pre ++ hooks.preReboot
            );
        in
        pkgs.runCommand "drbd-synced-hook-test" { nativeBuildInputs = [ pkgs.jq ]; } ''
          bash ${./drbd-synced-test.sh} ${hook "drbd-synced"} ${hook "drbd-synced-before-reboot"} ${hook "k3s-drain"}
          touch $out
        '';

      iscsi-replacement-timeout-script =
        let
          inherit (inputs.self.nixosConfigurations.d1) config pkgs;
        in
        pkgs.runCommand "iscsi-replacement-timeout-test" { } ''
          bash ${../nixos/iscsi-replacement-timeout-test.sh} ${config.systemd.services.iscsi-replacement-timeout.serviceConfig.ExecStart} 600
          touch $out
        '';
    }
    // builtins.listToAttrs (
      builtins.genList (
        i:
        let
          idx = toString (i + 1);
        in
        {
          name = "d${idx}-build";
          value = inputs.self.nixosConfigurations."d${idx}".config.system.build.toplevel;
        }
      ) 3
    );
  };
}
