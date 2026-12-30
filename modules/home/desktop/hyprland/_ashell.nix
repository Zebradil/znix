{
  config,
  inputs,
  pkgs,
  ...
}:
let
  monocle-dots = pkgs.writeShellApplication {
    name = "monocle-dots";
    runtimeInputs = [
      pkgs.hyprland
      pkgs.jq
      pkgs.socat
    ];
    text = ''
      order='{}'
      print_dots() {
        local ws clients out
        ws=$(hyprctl activeworkspace -j) && clients=$(hyprctl clients -j) || return 0
        out=$(jq -nc --argjson prev "$order" --argjson ws "$ws" --argjson clients "$clients" \
          -f ${./monocle-dots.jq}) || return 0
        order=''${out%%$'\n'*}
        printf '%s\n' "''${out#*$'\n'}"
      }

      print_dots
      socat -U - UNIX-CONNECT:"$XDG_RUNTIME_DIR/hypr/$HYPRLAND_INSTANCE_SIGNATURE/.socket2.sock" |
        while IFS= read -r line; do
          case "''${line%%>>*}" in
            openwindow | closewindow | movewindow | activewindow | workspace | focusedmon | \
              togglegroup | moveintogroup | moveoutofgroup | changefloatingmode | \
              configreloaded | custom)
              # Some events precede the layout update they announce.
              sleep 0.05
              print_dots
              ;;
          esac
        done
    '';
  };
in
{
  programs.ashell = {
    enable = true;
    package = inputs.ashell.packages.${pkgs.stdenv.hostPlatform.system}.default;
    systemd.enable = true;
    settings = {
      appearance = {
        font_name = "IosevkaTerm Nerd Font";
        scale_factor = 1.04;
        bar = {
          surface = "solid";
          padding = [
            "none"
            "xxs"
          ];
        };

        success_color = "#a6e3a1";
        text_color = "#cdd6f4";
        workspace_colors = [
          "#fab387"
          "#b4befe"
          "#cba6f7"
        ];

        primary_color = {
          base = "#fab387";
          text = "#1e1e2e";
        };

        danger_color = {
          base = "#f38ba8";
          weak = "#f9e2af";
        };

        background_color = {
          base = "#1e1e2e";
          weak = "#313244";
          strong = "#45475a";
        };
      };
      keyboard_layout.labels = {
        "English (US)" = "US";
        "English (Dvorak)" = "Dv";
        "Russian (phonetic, Dvorak)" = "Ё";
        "Russian (phonetic)" = "Я";
      };
      modules = {
        center = [
          "WindowTitle"
        ];
        left = [
          "Workspaces"
          "MonocleDots"
        ];
        right = [
          "KeyboardLayout"
          "SystemInfo"
          [
            "Tempo"
            "Tray"
            "Privacy"
            "Settings"
          ]
        ];
      };
      CustomModule = [
        {
          name = "MonocleDots";
          type = "Text";
          listen_cmd = "${monocle-dots}/bin/monocle-dots";
        }
      ];
      workspaces = {
        visibility_mode = "MonitorSpecific";
      };
    };
  };

  # Hot-reload does not apply bar surface/layout changes; restart on any config change.
  systemd.user.services.ashell.Unit.X-Restart-Triggers = [
    config.xdg.configFile."ashell/config.toml".source
  ];
}
