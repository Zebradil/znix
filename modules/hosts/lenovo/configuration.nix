{ inputs, ... }:
{
  # lenovo — ThinkPad T480s, a family laptop for video calls and browsing.
  # One desktop user (alis) on GNOME; administered over SSH as suok.
  flake.modules.nixos.lenovo =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    {
      imports =
        (with inputs.self.modules.nixos; [
          audio
          boot
          gnome
          home-manager
          laptop
          lenovo-disko
          lenovo-hardware
          locale
          metrics-push
          nix-builder-client
          nix-settings
          openssh
          pki
          pull-upgrade
          sops
          suok
          wireless
        ])
        ++ [ inputs.disko.nixosModules.disko ];

      networking.hostName = "lenovo";
      system.stateVersion = "26.11";

      znix = {
        boot.enable = true;
        laptop.enable = true;
        pullUpgrade.enable = true;
        wireless.enable = true;
      };

      zramSwap.enable = true;
      # BIOS, NVMe and Thunderbolt firmware come from LVFS.
      services.fwupd.enable = true;

      # Keeps remote administration alive through GNOME's idle suspend: one
      # sleep lock held while on AC with a logged-in SSH session.
      systemd.services.ssh-sleep-inhibitor =
        let
          sshOnAc = pkgs.writeShellScript "ssh-on-ac" ''
            [ "$(cat /sys/class/power_supply/AC/online)" = 1 ] || exit 1
            for s in $(loginctl list-sessions --no-legend | awk '{print $1}'); do
              props=$(loginctl show-session "$s" -p Service -p State 2>/dev/null) || continue
              grep -qx Service=sshd <<<"$props" && ! grep -qx State=closing <<<"$props" && exit 0
            done
            exit 1
          '';
        in
        {
          description = "Block sleep while on AC with an SSH login open";
          wantedBy = [ "multi-user.target" ];
          path = [ pkgs.gawk ];
          serviceConfig = {
            Restart = "on-failure";
            RestartSec = "10s";
          };
          # shortcut: polls every 10 s, so a login can go unprotected that long;
          # switch to logind D-Bus signals if that ever matters.
          script = ''
            while true; do
              if ${sshOnAc}; then
                systemd-inhibit --what=sleep --who=ssh-sleep-inhibitor \
                  --why="SSH login open on AC" \
                  ${pkgs.runtimeShell} -c 'while ${sshOnAc}; do sleep 10; done'
              fi
              sleep 10
            done
          '';
        };

      # A home laptop: a fixed zone beats GeoClue lookups, which time out here
      # and leave the clock on UTC. locale's default Europe/Berlin applies.
      services.automatic-timezoned.enable = lib.mkForce false;

      i18n.extraLocales = [ "ru_RU.UTF-8/UTF-8" ];
      services.xserver.xkb.layout = "us,ru";

      # Her login and UI language carry over from the previous install.
      sops.secrets.alis-password = {
        sopsFile = ../../../secrets/hosts/lenovo.yaml;
        neededForUsers = true;
      };
      users.users.alis = {
        isNormalUser = true;
        description = "Alis";
        hashedPasswordFile = config.sops.secrets.alis-password.path;
        extraGroups = [ "networkmanager" ];
      };
      # Keeps GNOME Settings showing her language; GDM's LANG from it loses to
      # /etc/set-environment, so the session language comes from home-manager.
      systemd.tmpfiles.rules = [
        ''f /var/lib/AccountsService/users/alis 0600 root root - [User]\nLanguages=ru_RU.UTF-8;\n''
      ];
      home-manager = {
        # Moves aside the skeleton dotfiles carried over from the old install.
        backupFileExtension = "pre-hm";
        users.alis = {
          home.stateVersion = "26.11";
          home.language.base = "ru_RU.UTF-8";
          # The GNOME session starts through a login shell, which reads
          # home.language only from the ~/.profile bash management writes.
          programs.bash.enable = true;
        };
      };

      services.printing = {
        enable = true;
        drivers = [ pkgs.brlaser ];
      };
      # Driverless printer discovery, and lenovo.local for colmena: the
      # router names only one of the laptop's DHCP leases.
      services.avahi = {
        enable = true;
        nssmdns4 = true;
        settings.publish = {
          disable-publishing = false;
          publish-addresses = true;
        };
      };
      hardware.printers.ensurePrinters = [
        {
          name = "Brother-DCP-L2530DW";
          location = "Home";
          deviceUri = "socket://192.168.1.35:9100";
          # shortcut: brlaser has no DCP-L2530DW entry; the L2537DW is its
          # regional twin. Switch to IPP Everywhere if prints come out wrong.
          model = "drv:///brlaser.drv/brl2537d.ppd";
          ppdOptions.PageSize = "A4";
        }
      ];
      hardware.printers.ensureDefaultPrinter = "Brother-DCP-L2530DW";

      programs = {
        firefox.enable = true;
        zoom-us.enable = true;
      };
      environment.systemPackages = with pkgs; [
        google-chrome
        hunspellDicts.de_DE
        hunspellDicts.en_US
        hunspellDicts.ru_RU
        libreoffice
        telegram-desktop
      ];
    };
}
