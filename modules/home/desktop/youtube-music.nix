_: {
  flake.modules.homeManager.youtube-music =
    {
      lib,
      config,
      pkgs,
      isDarwin,
      ...
    }:
    lib.mkIf (!isDarwin) (
      let
        # Own profile, so persisting the login does not persist all of Brave.
        profileDir = ".config/youtube-music";
        base = {
          xdg.desktopEntries.youtube-music = {
            name = "YouTube Music";
            exec = "${lib.getExe pkgs.brave} --user-data-dir=${config.home.homeDirectory}/${profileDir} --no-first-run --no-default-browser-check --app=https://music.youtube.com/";
            icon = "brave-browser";
            categories = [
              "AudioVideo"
              "Audio"
              "Player"
            ];
          };
          wayland.windowManager.hyprland.settings.window_rule = [
            {
              name = "youtube-music";
              # Chromium derives an app window's class from the URL it opens.
              match.class = "^brave-music\\.youtube\\.com__.*$";
              workspace = "4";
            }
          ];
        };
        impermanence = lib.mkIf config.znix.impermanence.enable {
          home.persistence."/persist".directories = [ profileDir ];
        };
      in
      lib.mkMerge [
        base
        impermanence
      ]
    );
}
