_: {
  flake.modules.homeManager.brave =
    {
      lib,
      config,
      pkgs,
      ...
    }:
    let
      base = {
        home.packages = with pkgs; [
          # Sites sizing text from the window width cancel out display scaling.
          # A flag, because the profile is not persisted.
          (brave.override { commandLineArgs = "--blink-settings=minimumFontSize=12"; })
        ];
      };
      impermanence = lib.mkIf config.znix.impermanence.enable {
        # home.persistence."/persist".directories = [ ".config/brave" ];
      };
    in
    lib.mkMerge [
      base
      impermanence
    ];
}
