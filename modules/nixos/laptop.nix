_: {
  flake.modules.nixos.laptop =
    {
      config,
      lib,
      ...
    }:
    {
      options.znix.laptop.enable = lib.mkEnableOption "laptop power and display management";

      config = lib.mkIf config.znix.laptop.enable {
        services = {
          upower.enable = true;
          # TLP saves power on battery and mostly stops on AC (runtime PM,
          # WiFi power save and ABM off; performance platform profile). It
          # never autosuspends HID or audio USB devices, which drop the
          # input that wakes them. tlp-pd serves the power-profiles-daemon
          # D-Bus API that ashell and GNOME use; GNOME enables the real daemon
          # by default, which conflicts with TLP.
          power-profiles-daemon.enable = false;
          tlp = {
            enable = true;
            pd.enable = true;
            settings.SOUND_POWER_SAVE_ON_AC = 0;
          };
          hardware.bolt.enable = true;
          logind.settings.Login = {
            HandleLidSwitch = "suspend";
            HandleLidSwitchExternalPower = "ignore";
            HandlePowerKey = "suspend";
            HandlePowerKeyLongPress = "poweroff";
          };
        };

        hardware.graphics.enable = true;
      };
    };
}
