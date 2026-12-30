{ inputs, ... }:
{
  flake-file.inputs = {
    firefox-addons = {
      url = "gitlab:rycee/nur-expressions?dir=pkgs/firefox-addons";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  flake.modules.homeManager.firefox =
    {
      pkgs,
      lib,
      config,
      ...
    }:
    let
      addons = (inputs.firefox-addons.overlays.default pkgs pkgs).firefox-addons;
      base = {
        home.sessionVariables.MOZ_ENABLE_WAYLAND = "1";

        # Without an explicit default, the XDG portal picks the first .desktop
        # handling these schemes; brave-browser.desktop sorts before firefox.desktop.
        xdg.mimeApps = {
          enable = true;
          defaultApplications = builtins.listToAttrs (
            map (t: lib.nameValuePair t "firefox.desktop") [
              "text/html"
              "x-scheme-handler/http"
              "x-scheme-handler/https"
            ]
          );
        };

        # Extensions are managed declaratively via `extensions.packages`.
        # Firefox persists extension enabled/disabled state in `extensions.json`,
        # which conflicts with declarative management after reboot (via impermanence).
        # This activation script removes stale state so home-manager's extensions
        # are properly recognized on each activation.
        home.activation.firefoxExtensionCleanup = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
          for profile in "$HOME"/.mozilla/firefox/*/; do
            rm -f "''${profile}extensions.json" "''${profile}addonStartup.json.lz4"
          done
        '';

        programs.firefox = {
          enable = true;
          # Pin the legacy profile dir (~/.mozilla/firefox). Since
          # home.stateVersion >= 25.05, home-manager defaults configPath to the
          # XDG dir (~/.config/mozilla/firefox), but the nixpkgs Firefox wrapper
          # sets MOZ_LEGACY_PROFILES=1, which both forces the ~/.mozilla dir AND
          # disables Firefox's per-install "dedicated profile" feature so the
          # declarative named `default` profile below is actually honored. Going
          # XDG would require unsetting that flag, which makes Firefox ignore this
          # profile and auto-create a fresh per-install profile on every update.
          configPath = ".mozilla/firefox";
          nativeMessagingHosts = with pkgs; [
            tridactyl-native
          ];
          profiles.default = {
            extensions.packages = with addons; [
              onepassword-password-manager
              auto-tab-discard
              bitwarden
              consent-o-matic
              don-t-fuck-with-paste
              # external-application
              multi-account-containers
              refined-github
              re-enable-right-click
              sidebery
              single-file
              sponsorblock
              tridactyl
              ublock-origin
              # video-downloadhelper
              # zoom-redirector
            ];

            search = {
              force = true;
              default = "google";
              privateDefault = "ddg";
              order = [
                "kagi"
                "ddg"
                "google"
              ];
              engines = {
                kagi = {
                  name = "Kagi";
                  urls = [ { template = "https://kagi.com/search?q={searchTerms}"; } ];
                  icon = "https://kagi.com/favicon.ico";
                };
                bing.metaData.hidden = true;
              };
            };
            userChrome = ''
              /* Hide tab bar — Sidebery is used for vertical tabs */
              #TabsToolbar {
                opacity: 0;
                pointer-events: none;
              }
              #TabsToolbar:not([titlepreface=""]) {
                visibility: collapse !important;
              }
              .titlebar-spacer[type="pre-tabs"],
              .titlebar-spacer[type="post-tabs"] {
                border-inline-end: none !important;
              }

              /* Merge address bar into titlebar area */
              #TabsToolbar {
                position: absolute;
              }
              #nav-bar-customization-target {
                margin-left: 7em;
              }
            '';
            bookmarks = { };
            settings = {
              # Enable custom css (userChrome.css)
              "toolkit.legacyUserProfileCustomizations.stylesheets" = true;

              "browser.startup.homepage" = "about:home";
              # Restore previous session on startup
              "browser.startup.page" = 3;

              # Disable irritating first-run stuff
              "browser.disableResetPrompt" = true;
              "browser.download.panel.shown" = true;
              "browser.feeds.showFirstRunUI" = false;
              "browser.messaging-system.whatsNewPanel.enabled" = false;
              "browser.rights.3.shown" = true;
              "browser.shell.checkDefaultBrowser" = false;
              "browser.shell.defaultBrowserCheckCount" = 1;
              "browser.startup.homepage_override.mstone" = "ignore";
              "browser.uitour.enabled" = false;
              "startup.homepage_override_url" = "";
              "trailhead.firstrun.didSeeAboutWelcome" = true;
              "browser.bookmarks.restore_default_bookmarks" = false;
              "browser.bookmarks.addedImportButton" = true;

              # Save regular downloads directly into ~/Downloads.
              # Use "Save Link As..." when a one-off destination is needed.
              "browser.download.useDownloadDir" = true;

              # Disable crappy home activity stream page
              "browser.newtabpage.activity-stream.feeds.topsites" = false;
              "browser.newtabpage.activity-stream.showSponsoredTopSites" = false;
              "browser.newtabpage.activity-stream.improvesearch.topSiteSearchShortcuts" = false;
              "browser.newtabpage.blocked" = lib.genAttrs [
                # Youtube
                "26UbzFJ7qT9/4DhodHKA1Q=="
                # Facebook
                "4gPpjkxgZzXPVtuEoAL9Ig=="
                # Wikipedia
                "eV8/WsSLxHadrTL1gAxhug=="
                # Reddit
                "gLv0ja2RYVgxKdp0I5qwvA=="
                # Amazon
                "K00ILysCaEq8+bEqV/3nuw=="
                # Twitter
                "T9nJot5PurhJSy8n038xGA=="
              ] (_: 1);

              # Disable some telemetry
              "app.shield.optoutstudies.enabled" = false;
              "browser.discovery.enabled" = false;
              "browser.newtabpage.activity-stream.feeds.telemetry" = false;
              "browser.newtabpage.activity-stream.telemetry" = false;
              "browser.ping-centre.telemetry" = false;
              "datareporting.healthreport.service.enabled" = false;
              "datareporting.healthreport.uploadEnabled" = false;
              "datareporting.policy.dataSubmissionEnabled" = false;
              "datareporting.sessions.current.clean" = true;
              "devtools.onboarding.telemetry.logged" = false;
              "toolkit.telemetry.archive.enabled" = false;
              "toolkit.telemetry.bhrPing.enabled" = false;
              "toolkit.telemetry.enabled" = false;
              "toolkit.telemetry.firstShutdownPing.enabled" = false;
              "toolkit.telemetry.hybridContent.enabled" = false;
              "toolkit.telemetry.newProfilePing.enabled" = false;
              "toolkit.telemetry.prompted" = 2;
              "toolkit.telemetry.rejected" = true;
              "toolkit.telemetry.reportingpolicy.firstRun" = false;
              "toolkit.telemetry.server" = "";
              "toolkit.telemetry.shutdownPingSender.enabled" = false;
              "toolkit.telemetry.unified" = false;
              "toolkit.telemetry.unifiedIsOptIn" = false;
              "toolkit.telemetry.updatePing.enabled" = false;

              # Prevent Firefox from auto-disabling externally installed extensions
              # (home-manager installs extensions as "external", which Firefox disables by default)
              "extensions.autoDisableScopes" = 0;

              # Disable fx accounts
              "identity.fxaccounts.enabled" = false;
              # Disable "save password" prompt
              "signon.rememberSignons" = false;
              # Harden
              "privacy.trackingprotection.enabled" = true;
              "dom.security.https_only_mode" = true;
              # Tabs in titlebar (required for userChrome.css to fully hide the tab bar)
              "browser.tabs.inTitlebar" = 1;
              # Ctrl+Tab switches to most recently used tab and shows tab previews
              "browser.ctrlTab.sortByRecentlyUsed" = true;

              # Below 14 physical px, Iosevka's "m" smears into a block on a 1440p
              # monitor; 12px is 15 physical px at its 1.25 scale.
              "font.minimum-size.x-western" = 12;
              "font.minimum-size.x-unicode" = 12;
              # Firefox otherwise renders text in some layers, such as GitHub
              # diffs, with grayscale antialiasing.
              "gfx.webrender.quality.force-subpixel-aa-where-possible" = true;

              # Vertical tabs
              "sidebar.verticalTabs" = false;
              "sidebar.revamp" = false;
              "sidebar.main.tools" = [
                "history"
                "bookmarks"
              ];
              # Layout
              "browser.uiCustomization.state" = builtins.toJSON {
                placements = {
                  unified-extensions-area = [ ];
                  widget-overflow-fixed-list = [ ];
                  nav-bar = [
                    "back-button"
                    "forward-button"
                    "vertical-spacer"
                    "stop-reload-button"
                    "urlbar-container"
                    "downloads-button"
                    "ublock0_raymondhill_net-browser-action"
                    "_testpilot-containers-browser-action"
                    "reset-pbm-toolbar-button"
                    "unified-extensions-button"
                  ];
                  toolbar-menubar = [ "menubar-items" ];
                  TabsToolbar = [ ];
                  vertical-tabs = [ "tabbrowser-tabs" ];
                  PersonalToolbar = [ "personal-bookmarks" ];
                };
                seen = [
                  "save-to-pocket-button"
                  "developer-button"
                  "ublock0_raymondhill_net-browser-action"
                  "_testpilot-containers-browser-action"
                  "screenshot-button"
                ];
                dirtyAreaCache = [
                  "nav-bar"
                  "PersonalToolbar"
                  "toolbar-menubar"
                  "TabsToolbar"
                  "widget-overflow-fixed-list"
                  "vertical-tabs"
                ];
                currentVersion = 23;
                newElementCount = 10;
              };
            };
          };
        };

      };
      impermanence = lib.mkIf config.znix.impermanence.enable {
        home.persistence."/persist".directories = [ ".mozilla/firefox" ];
      };
    in
    lib.mkMerge [
      base
      impermanence
    ];
}
