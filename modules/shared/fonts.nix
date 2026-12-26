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
      # Aile is Iosevka's proportional variant.
      fonts.packages = [ (pkgs.iosevka-bin.override { variant = "Aile"; }) ];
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
            <prefer><family>Iosevka Aile</family></prefer>
          </alias>
        </fontconfig>
      '';
      fonts.fontconfig.defaultFonts = {
        sansSerif = [ "Iosevka Aile" ];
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
