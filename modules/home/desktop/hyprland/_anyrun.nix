{ lib, pkgs, ... }:
let
  hl = import ./_lua.nix { inherit lib; };
  # Shared CSS — applied both to the main launcher and the picker overlay.
  # Explicit resets instead of `all: unset` to avoid breaking GTK4 internals.
  css = /* css */ ''
    * {
      font-family: "IosevkaTerm Nerd Font", monospace;
      font-size: 14px;
      color: #cdd6f4;
      background: transparent;
      border: none;
      margin: 0;
      padding: 0;
    }

    #window,
    #overlay {
      background: transparent;
    }

    #main {
      background: #1e1e2e;
      border: 1px solid #45475a;
      border-radius: 12px;
      padding: 8px;
      box-shadow: 0 8px 32px rgba(0,0,0,0.7);
    }

    entry {
      background: #313244;
      border-radius: 8px;
      padding: 8px 12px;
      margin-bottom: 4px;
    }

    entry:focus {
      border: 1px solid #cba6f7;
    }

    #plugin {
      color: #6c7086;
      font-size: 12px;
      padding: 2px 8px;
    }

    row {
      border-radius: 8px;
      padding: 4px 8px;
    }

    row:selected,
    row:hover {
      background: #313244;
    }
  '';

  anyrun-pick = import ./_anyrun-pick.nix { inherit pkgs; };

  wifi-picker = pkgs.writeShellApplication {
    name = "wifi-picker";
    runtimeInputs = [
      anyrun-pick
      pkgs.gawk
      pkgs.libnotify
      pkgs.networkmanager
    ];
    text = ''
      networks=$(nmcli -t -f SSID,SIGNAL,SECURITY device wifi list --rescan yes 2>/dev/null \
        | sort -t: -k2 -rn \
        | awk -F: 'NF>=3 && $1 != "" {
            gsub(/\\:/, ":", $1)
            printf "%s (%s%%, %s)\n", $1, $2, $3
          }' \
        | awk '!seen[$0]++')

      if [[ -z "$networks" ]]; then
        notify-send -u critical "WiFi" "No networks found"
        exit 1
      fi

      chosen=$(printf '%s\n' "$networks" | anyrun-pick)
      [[ -z "$chosen" ]] && exit 0

      ssid="''${chosen%% (*}"
      nmcli device wifi connect "$ssid" && notify-send "WiFi" "Connected to $ssid"
    '';
  };

  perf-picker = pkgs.writeShellApplication {
    name = "perf-picker";
    runtimeInputs = [
      anyrun-pick
      pkgs.libnotify
      pkgs.power-profiles-daemon
      pkgs.gnused
    ];
    text = ''
      # The sed capture keeps powerprofilesctl's two-character active marker
      # ("* " or "  ") so the picker shows it; strip it back off before use.
      chosen=$(powerprofilesctl list \
        | sed -nE 's/^([* ]{2}[a-z-]+):$/\1/p' \
        | anyrun-pick)
      [[ -z "$chosen" ]] && exit 0
      profile="''${chosen:2}"
      powerprofilesctl set "$profile"
      notify-send "Performance" "Profile: $profile"
    '';
  };
in
{
  programs.anyrun = {
    enable = true;
    config = {
      plugins = map (p: "${pkgs.anyrun}/lib/lib${p}.so") [
        "actions"
        "applications"
        "dictionary"
        "nix_run"
        "randr"
        "rink"
        "shell"
        "symbols"
        "translate"
      ];
      closeOnClick = true;
      hidePluginInfo = true;
      width.fraction = 0.3;
      y.fraction = 0.2;
    };
    # extraCss = css;
  };

  systemd.user.services.anyrun-daemon = {
    Unit = {
      Description = "Anyrun daemon";
      After = [ "hyprland-session.target" ];
    };
    Service = {
      ExecStart = "${pkgs.anyrun}/bin/anyrun daemon";
      Restart = "on-failure";
      RestartSec = 5;
      # Apps launched from anyrun are the daemon's children in this cgroup;
      # restarting the daemon (e.g. on home-manager switch) must not kill them.
      KillMode = "process";
    };
    Install.WantedBy = [ "hyprland-session.target" ];
  };

  home.packages = [
    wifi-picker
    perf-picker
  ];

  wayland.windowManager.hyprland.settings.bind = [
    (hl.bindExec "SUPER + SHIFT + W" "hypr-exec wifi-picker")
    (hl.bindExec "SUPER + SHIFT + P" "hypr-exec perf-picker")
  ];
}
