{ pkgs, ... }:
let
  # A non-table argument to hl.dsp.dpms silently means "toggle".
  dpms = action: "hyprctl dispatch 'hl.dsp.dpms({ action = \"${action}\" })'";
in
{
  services.hypridle = {
    enable = true;
    settings = {
      general = {
        # Own scope: restarting hypridle must not kill a live lock screen,
        # which would leave Hyprland's "lockdead" screen behind.
        lock_cmd = "pidof hyprlock || ${pkgs.app2unit}/bin/app2unit -- hyprlock --grace 5";
        before_sleep_cmd = "loginctl lock-session";
        after_sleep_cmd = dpms "on";
      };
      listener = [
        {
          timeout = 300; # 5 min: dim screen
          on-timeout = "brightnessctl -s set 10";
          on-resume = "brightnessctl -r";
        }
        {
          timeout = 600; # 10 min: display off
          on-timeout = dpms "off";
          on-resume = dpms "on";
        }
        {
          # 60 min: suspend on battery only; before_sleep_cmd locks first.
          # Fires once per idle period: unplugging AC while idle won't trigger it.
          timeout = 3600;
          on-timeout = "${pkgs.systemd}/bin/systemd-ac-power || systemctl suspend";
        }
      ];
    };
  };
}
