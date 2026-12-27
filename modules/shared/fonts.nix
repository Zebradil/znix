_:
let
  commonFonts =
    { pkgs, ... }:
    {
      fonts.packages = with pkgs; [
        nerd-fonts.iosevka-term
        noto-fonts-color-emoji
      ];
    };

  nixosFonts =
    { pkgs, ... }:
    {
      # UI font, picked in a blind comparison at 14px on a 1440p monitor. Next
      # best, in order: Inter, Fira Sans, Noto Sans, Geist.
      fonts.packages = [ pkgs.roboto ];
      # Low-DPI monitors have too few pixels for grayscale small text.
      fonts.fontconfig.subpixel.rgba = "rgb";
      # GitHub lists Helvetica and Liberation Mono before the generic families,
      # and both resolve to installed fonts. ui-monospace leads its code list.
      fonts.fontconfig.localConf = ''
        <?xml version="1.0"?>
        <!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
        <fontconfig>
          <alias binding="same">
            <family>ui-monospace</family>
            <prefer><family>IosevkaTerm Nerd Font</family></prefer>
          </alias>
          <alias binding="same">
            <family>Helvetica</family>
            <prefer><family>Roboto</family></prefer>
          </alias>
        </fontconfig>
      '';
      fonts.fontconfig.defaultFonts = {
        sansSerif = [ "Roboto" ];
        monospace = [
          "IosevkaTerm Nerd Font"
          "Noto Color Emoji"
        ];
        emoji = [ "Noto Color Emoji" ];
      };

      environment.systemPackages = [
        pkgs.font-manager
      ];
    };
in
{
  flake.modules.nixos.fonts = {
    imports = [
      commonFonts
      nixosFonts
    ];
  };
  flake.modules.darwin.fonts = commonFonts;
}
