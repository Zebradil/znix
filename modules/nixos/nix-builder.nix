{ config, lib, ... }:
let
  inherit (config.flake.lib) sshHosts sshTailnetMatch;
  inherit (sshHosts) daddy;

  k3sNodes = (import ../flake/_k3s-nodes.nix { inherit config lib; }).nodes;

  # Clients authenticate with their own SSH host key, so no extra secret has
  # to be distributed: the nix daemon runs as root and can read it.
  clientHostKeys = {
    tuxedo = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPuIvTIOpTTmf/v7zyZXQrDQwcce3VKR86IEn2IjsVS8";
    lenovo = lib.fileContents ../../secrets/hosts/lenovo/ssh_host_ed25519.key.pub;
  }
  // lib.genAttrs k3sNodes (host: sshHosts.${host}.hostKey);

  # CI runners build here without being able to inject unsigned paths.
  ciKeys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB0iD34JlFWilQpD1kreFa1K3O22ZFKTERsKA2CJqp74 nixci-spike"
  ];

  # The forced command limits a leaked key to talking to the store.
  storeOnly = nix: k: ''restrict,command="${nix}/bin/nix-daemon --stdio" ${k}'';
in
{
  flake.modules.nixos.nix-builder-server =
    {
      config,
      lib,
      options,
      ...
    }:
    let
      kvmFeatureConf = "/run/nix-kvm-system-feature.conf";
    in
    {
      users.groups.nixremote = { };
      users.users.nixremote = {
        isSystemUser = true;
        group = "nixremote";
        useDefaultShell = true;
        openssh.authorizedKeys.keys = map (storeOnly config.nix.package) (lib.attrValues clientHostKeys);
      };

      users.groups.nixci = { };
      users.users.nixci = {
        isSystemUser = true;
        group = "nixci";
        useDefaultShell = true;
        openssh.authorizedKeys.keys = map (storeOnly config.nix.package) ciKeys;
      };

      # Trusted so clients can upload their unsigned build inputs. nixci stays
      # untrusted: a CI job must not poison the store other clients use.
      nix.settings.trusted-users = [ "nixremote" ];

      # Lets clients offload builds for the aarch64 RPi (toddler); emulated, slow.
      boot.binfmt.emulatedSystems = [ "aarch64-linux" ];

      # NixOS lists `kvm` among the system features whether or not /dev/kvm
      # exists. With SVM or VMX off in the firmware, a VM test still lands here
      # and QEMU falls back to software emulation, too slow for the test
      # driver's timeouts. Advertise `kvm` only while /dev/kvm exists, so such a
      # build is refused at once with Nix's missing-feature error.
      nix.settings.system-features = lib.mkForce (
        lib.remove "kvm" (options.nix.settings.type.getSubOptions [ ]).system-features.default
      );
      # `!include` skips a missing file.
      nix.extraOptions = "!include ${kvmFeatureConf}";
      systemd.services.nix-kvm-system-feature = {
        description = "Advertise the kvm system feature when /dev/kvm exists";
        wantedBy = [ "nix-daemon.service" ];
        before = [ "nix-daemon.service" ];
        after = [ "systemd-modules-load.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          if [ -c /dev/kvm ]; then
            echo "extra-system-features = kvm" > ${kvmFeatureConf}
          else
            echo "/dev/kvm is missing: not advertising the kvm system feature" >&2
            : > ${kvmFeatureConf}
          fi
        '';
      };
    };

  flake.modules.nixos.nix-builder-client =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.znix.nixBuilder;
      sshKey = (lib.head (lib.filter (k: k.type == "ed25519") config.services.openssh.hostKeys)).path;
    in
    {
      options.znix.nixBuilder.roaming = lib.mkEnableOption ''
        reaching the builder over the tailnet while it answers there, and over
        the LAN otherwise, for a client that leaves the LAN
      '';

      config = {
        nix.distributedBuilds = true;
        nix.buildMachines = [
          {
            hostName = if cfg.roaming then "daddy" else daddy.lan;
            protocol = "ssh-ng";
            sshUser = "nixremote";
            inherit sshKey;
            systems = [
              "x86_64-linux"
              "aarch64-linux"
            ];
            maxJobs = 8;
            speedFactor = 2;
            supportedFeatures = [
              "big-parallel"
              "kvm"
              "nixos-test"
            ];
          }
        ];
        # Let the builder fetch dependencies from its own caches instead of
        # receiving them over the client's uplink.
        nix.settings.builders-use-substitutes = true;

        programs.ssh.knownHosts.daddy = {
          hostNames = [ daddy.lan ];
          publicKey = daddy.hostKey;
        };
        # The nix daemon runs as root and reads only the system ssh_config.
        # Root's writable known_hosts is ignored, so only the key above passes.
        programs.ssh.extraConfig =
          lib.optionalString cfg.roaming ''
            ${sshTailnetMatch pkgs "daddy" daddy}
              HostName ${daddy.tailnet}
          ''
          + ''
            Host daddy ${daddy.lan}
              HostName ${daddy.lan}
              HostKeyAlias ${daddy.lan}
              UserKnownHostsFile /dev/null
              StrictHostKeyChecking yes
          '';
      };
    };
}
