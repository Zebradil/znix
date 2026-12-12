{ lib, pkgs, ... }:
let
  hl = import ./_lua.nix { inherit lib; };

  wifi-picker = pkgs.writeShellApplication {
    name = "wifi-picker";
    runtimeInputs = [
      pkgs.fuzzel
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

      # fuzzel exits non-zero when the picker is dismissed.
      chosen=$(printf '%s\n' "$networks" | fuzzel --dmenu --prompt "WiFi: ") || exit 0

      ssid="''${chosen%% (*}"
      nmcli device wifi connect "$ssid" && notify-send "WiFi" "Connected to $ssid"
    '';
  };

  perf-picker = pkgs.writeShellApplication {
    name = "perf-picker";
    runtimeInputs = [
      pkgs.fuzzel
      pkgs.libnotify
      pkgs.power-profiles-daemon
      pkgs.gnused
    ];
    text = ''
      # The sed capture keeps powerprofilesctl's two-character active marker
      # ("* " or "  ") so the picker shows it; strip it back off before use.
      chosen=$(powerprofilesctl list \
        | sed -nE 's/^([* ]{2}[a-z-]+):$/\1/p' \
        | fuzzel --dmenu --prompt "Profile: ") || exit 0
      profile="''${chosen:2}"
      powerprofilesctl set "$profile"
      notify-send "Performance" "Profile: $profile"
    '';
  };
in
{
  programs.fuzzel = {
    enable = true;
    settings = {
      main = {
        font = "IosevkaTerm Nerd Font:size=14";
        terminal = "kitty -e";
        # Each launched app gets its own systemd scope, so restarting or
        # killing any service never takes user apps down with it.
        launch-prefix = "${pkgs.app2unit}/bin/app2unit --fuzzel-compat --";
      };
      colors = {
        background = "1e1e2eff";
        text = "cdd6f4ff";
        prompt = "6c7086ff";
        placeholder = "6c7086ff";
        input = "cdd6f4ff";
        match = "cba6f7ff";
        selection = "313244ff";
        selection-text = "cdd6f4ff";
        selection-match = "cba6f7ff";
        border = "45475aff";
      };
      border = {
        width = 1;
        radius = 12;
      };
    };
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
