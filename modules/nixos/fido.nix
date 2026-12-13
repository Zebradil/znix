_: {
  flake.modules.nixos.fido =
    {
      config,
      lib,
      ...
    }:
    {
      options.znix.fido.enable = lib.mkEnableOption "FIDO U2F/YubiKey PAM";

      config = lib.mkIf config.znix.fido.enable {
        security.pam.u2f.settings.cue = true;
        security.pam.services = {
          login.u2fAuth = true;
          sudo.u2fAuth = true;
          hyprlock = {
            u2fAuth = true;
            # Password before FIDO: a pam_u2f touch wait opened right before
            # suspend hangs on the stale device after resume, and hyprlock
            # drops keypresses while PAM is busy. Enter on an empty field
            # falls through to the key.
            rules.auth.u2f.order = config.security.pam.services.hyprlock.rules.auth.unix.order + 10;
          };
          polkit-1.u2fAuth = true;
        };
      };
    };
}
