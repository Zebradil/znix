{ inputs, ... }:
{
  # Shared base for the Dell XPS 9380 machines.
  flake.modules.nixos.dell-xps-9380 =
    { config, ... }:
    {
      imports =
        (with inputs.self.modules.nixos; [
          adguard
          boot
          cloudflare-dynamic-dns
          dell-xps-9380-disko
          dell-xps-9380-hardware
          iperf3-server
          k3s-agent
          k3s-node
          nix-builder-client
          nix-settings
          openssh
          pki
          sops
          suok
          tailscale
          dual-net
        ])
        ++ [ inputs.disko.nixosModules.disko ];

      znix = {
        boot.enable = true;
        dualNet.enable = true;
        k3sAgent.enable = true;

        tailscale = {
          enable = true;
          advertiseTags = [ "tag:k3s" ];
          authKeyFile = config.sops.secrets.tailscale-authkey.path;
        };

        cloudflareDynamicDns = {
          enable = true;
          configs.lan = {
            domains = [ "${config.networking.hostName}.lan.zebradil.dev" ];
            # Static wired IP (same value k3s advertises as node.k8s.lan). Read
            # as a constant, not off an interface, so the record stays correct
            # regardless of which link is up.
            ipcmd = "echo ${config.znix.k3sNode.selfLan}";
            stack = "ipv4";
          };
        };
      };

      # OAuth client secret for unattended Tailscale auth (advertises tag:k3s).
      sops.secrets.tailscale-authkey.sopsFile = ../../../secrets/hosts/k3s.yaml;

      system.stateVersion = "26.11";

      time.timeZone = "Europe/Berlin";
      i18n.defaultLocale = "en_US.UTF-8";

      # Headless: keep the panel dark behind the closed lid. A console blank is
      # not enough: whenever the last DRM client closes the card, the fbdev
      # helper restores its mode and relights the pipe while fbcon still counts
      # itself blanked, so the panel stays on until reboot. Forcing the
      # connector to disconnected keeps it out of every modeset. Undo with
      # `echo detect` to the same file for a local console.
      systemd.services.panel-off = {
        description = "Force the internal panel off";
        wantedBy = [ "multi-user.target" ];
        serviceConfig.Type = "oneshot";
        # An unmatched glob writes to the literal path and fails the unit.
        script = ''
          for s in /sys/class/drm/card*-eDP-1/status; do echo off >"$s"; done
        '';
      };

      # Always on AC, upright with the lid closed: a battery held at 100 % wears
      # fast and can swell. Dell's "Primarily AC" (Trickle) mode still charges
      # to full; Custom caps it. dell-laptop keeps written thresholds but uses
      # them only after charge_types switches to Custom, so the mode goes last.
      systemd.services.battery-charge-limit = {
        description = "Cap the battery charge at 80 %";
        wantedBy = [ "multi-user.target" ];
        serviceConfig.Type = "oneshot";
        script = ''
          b=/sys/class/power_supply/BAT0
          echo 70 >"$b/charge_control_start_threshold"
          echo 80 >"$b/charge_control_end_threshold"
          echo Custom >"$b/charge_types"
        '';
      };

      # Headless with the lid closed: nothing must ever suspend. Mask the sleep
      # targets and tell logind to ignore the lid on every power source.
      systemd.targets = {
        sleep.enable = false;
        suspend.enable = false;
        hibernate.enable = false;
        hybrid-sleep.enable = false;
      };
      services.logind.settings.Login = {
        HandleLidSwitch = "ignore";
        HandleLidSwitchExternalPower = "ignore";
        HandleLidSwitchDocked = "ignore";
      };
    };
}
