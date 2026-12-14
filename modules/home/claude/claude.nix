{ lib, inputs, ... }:
let
  # Renovate-sweep permissions: read + red-agent fix/merge after CI passes.
  # Shared across hosts via flake.lib.claude (see below).
  renovatePermissions = [
    "Bash(gh pr list:*)"
    "Bash(gh pr checks:*)"
    "Bash(gh pr view:*)"
    "Bash(gh run view:*)"
    "Bash(gh pr comment:*)"
    "Bash(git fetch:*)"
    "Bash(git worktree:*)"
    "Bash(git add:*)"
    "Bash(git commit:*)"
    "Bash(git push:*)"
    "Bash(gh pr review:*)"
    "Bash(gh pr merge:*)"
    "Bash(nix flake check)"
    "Bash(nixos-rebuild build:*)"
    "Bash(darwin-rebuild build:*)"
  ];

  claudeOptionsModule =
    { lib, ... }:
    {
      options.znix.claude = {
        assetsRoot = lib.mkOption {
          type = lib.types.path;
          # A store-path string with the flake source as context, not a scoped
          # copy. Consumers readDir/pathExists it at evaluation, which needs a
          # *valid* store path: `nix flake check --no-build` opens the store
          # read-only, so a builtins.path copy is only dry-run computed and any
          # read on it fails with "path '...' is not valid". The flake source
          # itself is always valid. The scoped copy that keeps the home
          # generation's hash on ai/ alone is minted where the symlink targets
          # are built (assetsStore).
          default = inputs.self + "/ai";
          description = ''
            Root path of the shared, tool-agnostic AI agent asset tree
            (AGENTS.md, skills/, agents/, commands/). Lives at the repo root
            (ai/), not under any single tool's module. Override to point at a
            flake input for an out-of-repo source.
          '';
        };

        extraSkillRoots = lib.mkOption {
          type = lib.types.listOf lib.types.path;
          default =
            map (sub: inputs.self + "/vendor/mattpocock-skills/${sub}") [
              "engineering"
              "productivity"
            ]
            ++ [ (inputs.self + "/vendor/orca-skills") ];
          description = ''
            Extra directories whose immediate children are skill bundles, merged
            into each profile's skills/ alongside assetsRoot/skills. Defaults to
            the vendir-managed mattpocock/skills and stablyai/orca trees (see
            vendir.yml).
          '';
        };

        knowRoot = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = ''
            Path to the user's PKB (personal knowledge base) repo on this host.
            When set, exported as KNOW_ROOT for shell sessions; the pkb-* helper
            scripts and the save-convo / save-note skills consume it.
          '';
        };

        defaultSettings = lib.mkOption {
          type = lib.types.attrs;
          default = {
            agentPushNotifEnabled = true;
            # Empty strings rather than `attribution = false`: versions before
            # 2.1.281 reject `false` and skip the whole settings file.
            attribution = {
              commit = "";
              pr = "";
              sessionUrl = false;
            };
            # Session recap shown after 5+ minutes away.
            awaySummaryEnabled = false;
            editorMode = "vim";
            # LSP tool is opt-in even on 2.x; servers wired via the local
            # znix-lsp @skills-dir plugin (see znix.lsp.servers), not a marketplace.
            env.ENABLE_LSP_TOOL = "1";
            model = "opus";
            effortLevel = "high";
            permissions = {
              defaultMode = "auto";
              additionalDirectories = [ "/nix/store" ];
            };
            remoteControlAtStartup = true;
            tui = "fullscreen";
            verbose = false;
            worktree.bgIsolation = "none";
          };
          description = ''
            settings.json defaults merged under every profile's settings.
            Per-profile settings win (deep merge via lib.recursiveUpdate).
          '';
        };

        profiles = lib.mkOption {
          default = { };
          description = "Claude Code profiles, keyed by name";
          type = lib.types.attrsOf (
            lib.types.submodule (
              { name, ... }:
              {
                options = {
                  enable = lib.mkEnableOption "claude profile ${name}";

                  configDir = lib.mkOption {
                    type = lib.types.str;
                    description = "Config directory path relative to $HOME";
                  };

                  command = lib.mkOption {
                    type = lib.types.str;
                    default = name;
                    description = "Wrapper script name placed on PATH";
                  };

                  runtimeEnv = lib.mkOption {
                    type = lib.types.attrsOf lib.types.str;
                    default = { };
                    description = "Env var name → shell snippet whose stdout becomes the value";
                  };

                  account = {
                    email = lib.mkOption {
                      type = lib.types.nullOr lib.types.str;
                      default = null;
                      description = ''
                        claude.ai account this profile must be signed in to. The
                        wrapper refuses to start (except `auth` subcommands) when
                        the config dir holds a login for another email, so a
                        sign-in that lands in the wrong dir cannot silently mix
                        accounts.
                      '';
                    };
                    orgUuid = lib.mkOption {
                      type = lib.types.nullOr lib.types.str;
                      default = null;
                      description = ''
                        Organization UUID the login must belong to (from
                        `claude auth status`). Checked by the wrapper like
                        email, and pinned for sign-in via forceLoginMethod and
                        forceLoginOrgUUID in settings.json.
                      '';
                    };
                  };

                  settings = lib.mkOption {
                    type = lib.types.attrs;
                    default = { };
                    description = "settings.json content; statusLine is computed automatically";
                  };

                  theme = lib.mkOption {
                    type = lib.types.nullOr lib.types.attrs;
                    default = null;
                    example = {
                      base = "dark";
                      overrides.promptBorder = "rgb(0,127,173)";
                    };
                    description = ''
                      Custom Claude Code theme ({ base, overrides }, optional name)
                      that tells this profile apart from others at a glance.
                      Written to themes/<profile name>.json and selected through
                      settings.theme; override keys are the colour names of the
                      built-in themes (claude, promptBorder, …).
                    '';
                  };

                  ponytail = lib.mkEnableOption "ponytail hooks/skills/commands for this profile";

                  worklog = lib.mkEnableOption "worklog Stop hook for this profile";

                  worklogName = lib.mkOption {
                    type = lib.types.str;
                    default = name;
                    description = ''
                      Label written into worklog records and used as the worklog
                      subdir. Collapse related profiles to a shared name (e.g. set
                      both company profiles to "trv") so they share one worklog.
                    '';
                  };

                  worklogSources = lib.mkOption {
                    default = [ ];
                    description = ''
                      Extra standup data sources (besides the worklog itself) the
                      /standup skill fetches for this profile. Each cmd is a shell
                      command emitting raw data; `{{since}}` is replaced with the
                      last-standup timestamp.
                    '';
                    type = lib.types.listOf (
                      lib.types.submodule {
                        options = {
                          name = lib.mkOption {
                            type = lib.types.str;
                            description = "Section label in the standup report";
                          };
                          cmd = lib.mkOption {
                            type = lib.types.str;
                            description = "Shell command emitting raw data; {{since}} → last-standup timestamp";
                          };
                          instruction = lib.mkOption {
                            type = lib.types.nullOr lib.types.str;
                            default = null;
                            description = "How the /standup skill should render this source's raw output.";
                          };
                        };
                      }
                    );
                  };

                  extraSkillRoots = lib.mkOption {
                    type = lib.types.listOf lib.types.path;
                    default = [ ];
                    description = ''
                      Skill roots for this profile only, merged after the global
                      znix.claude.extraSkillRoots. Same layout: immediate
                      children are skill bundles.
                    '';
                  };

                  excludeAssets = lib.mkOption {
                    default = { };
                    description = "Per-category asset names (without .md) to omit for this profile";
                    type = lib.types.submodule {
                      options = {
                        skills = lib.mkOption {
                          type = lib.types.listOf lib.types.str;
                          default = [ ];
                        };
                        agents = lib.mkOption {
                          type = lib.types.listOf lib.types.str;
                          default = [ ];
                        };
                        commands = lib.mkOption {
                          type = lib.types.listOf lib.types.str;
                          default = [ ];
                        };
                      };
                    };
                  };
                };
              }
            )
          );
        };
      };
      options.znix.mcpServers = lib.mkOption {
        type = lib.types.attrsOf lib.types.attrs;
        default = { };
        description = ''
          MCP servers registered in every enabled Claude Code profile, opencode,
          Codex, and Cursor. Entries use Claude Code's shape (type/url/oauth/headers)
          and are translated into each harness's own schema.

          Claude Code has no settings.json surface for MCP, so these are
          merged into its own state file ($CLAUDE_CONFIG_DIR/.claude.json) at
          activation; entries added by hand survive the merge, stale ones need
          `claude mcp remove -s user <name>`.

          OAuth credentials are not part of this: `claude mcp login <name>`
          stores them per config directory, so each profile signs in once.
        '';
      };
      config.znix.mcpServers.atlassian = lib.mkDefault {
        type = "http";
        url = "https://mcp.atlassian.com/v1/mcp";
      };
    };
in
{
  flake.lib.claude = {
    inherit renovatePermissions;

    # Personal knowledge base (zebradil/sklad). Named for the agents: a
    # company KB server would sit next to it, and the two must never be
    # confused. Authelia has no dynamic client registration, so the OAuth
    # client id is static (the same public client claude.ai and opencode use)
    # and the callback port fixed — it must match a `http://localhost:PORT/callback`
    # redirect URI registered on that client.
    personalKnowledgeBase = {
      type = "http";
      url = "https://sklad.zebradil.dev/mcp";
      oauth = {
        clientId = "sklad";
        callbackPort = 41234;
      };
    };

    # Shared `personal` profile skeleton. Hosts pass only their settings deltas;
    # base settings come from znix.claude.defaultSettings.
    mkPersonalProfile =
      {
        settings ? { },
      }:
      {
        enable = true;
        ponytail = true;
        configDir = ".config/personal-claude";
        command = "claude";
        extraSkillRoots = [ (inputs.self + "/vendor/docs-kit") ];
        settings = lib.recursiveUpdate {
          permissions.allow = renovatePermissions;
        } settings;
      };
  };

  flake.modules = {
    # znix.lsp.servers feeds both the Claude plugin and opencode renderers, so
    # pull it in wherever claude is imported.
    nixos.claude.imports = [
      claudeOptionsModule
      inputs.self.modules.nixos.lsp
    ];
    darwin.claude.imports = [
      claudeOptionsModule
      inputs.self.modules.darwin.lsp
    ];

    # Home scope needs the same schema so standalone home configs (no osConfig)
    # can set/read znix.claude.* directly. Registered as its own swept module so
    # every home config gets it, mirroring homeManager.lsp.
    homeManager.claude-options = claudeOptionsModule;

    homeManager.claude =
      {
        lib,
        config,
        pkgs,
        isDarwin,
        ...
      }:
      let
        profiles = config.znix.claude.profiles or { };
        enabled = lib.filterAttrs (_: p: p.enable) profiles;
        assetsRoot = config.znix.claude.assetsRoot;
        extraSkillRoots = config.znix.claude.extraSkillRoots or [ ];

        # Store copies feed the home.file symlink targets only; every
        # readDir/pathExists below goes through the root string instead, whose
        # context is the already-valid flake source (see the assetsRoot option).
        # Scoping the copy to the asset tree keeps the home generation's hash
        # tracking the assets, not every tracked file in the flake. Same reason
        # as znix.mkRepoLink (modules/home/repo-dir.nix).
        assetsStore = builtins.path {
          path = assetsRoot;
          name = "znix-ai-assets";
        };
        skillRootStore =
          root:
          builtins.path {
            path = root;
            name = "znix-skills-${builtins.unsafeDiscardStringContext (baseNameOf root)}";
          };

        # Local LSP plugin, loaded in-place as `znix-lsp@skills-dir` (no
        # marketplace, so it works on company profiles too). See znix.lsp.servers.
        lspServers = config.znix.lsp.servers or { };
        mkClaudeLsp =
          srv:
          {
            inherit (srv) command;
            extensionToLanguage = srv.extensions;
          }
          // lib.optionalAttrs (srv.args != [ ]) { inherit (srv) args; }
          // lib.optionalAttrs (srv.settings != { }) { inherit (srv) settings; };
        lspPluginJson = pkgs.writeText "znix-lsp-plugin.json" (
          builtins.toJSON {
            name = "znix-lsp";
            version = "0.0.0";
            lspServers = lib.mapAttrs (_: mkClaudeLsp) lspServers;
          }
        );
        # Enter inserts a newline; cmd+enter (Darwin) or ctrl+enter sends. Matches the opencode TUI binds.
        keybindingsFile = pkgs.writeText "claude-keybindings.json" (
          builtins.toJSON {
            "$schema" = "https://www.schemastore.org/claude-code-keybindings.json";
            bindings = [
              {
                context = "Chat";
                bindings = {
                  "enter" = "chat:newline";
                  ${if isDarwin then "cmd+enter" else "ctrl+enter"} = "chat:submit";
                };
              }
            ];
          }
        );
        knowRoot =
          if config.znix.claude.knowRoot != null then
            config.znix.claude.knowRoot
          else
            "${config.home.homeDirectory}/code/github.com/zebradil/know";

        mkAccountGuard =
          profile:
          let
            inherit (profile.account) email orgUuid;
            want = lib.concatStringsSep ", " (
              lib.optional (email != null) email ++ lib.optional (orgUuid != null) "org ${orgUuid}"
            );
          in
          lib.optionalString (email != null || orgUuid != null) ''
            state="$CLAUDE_CONFIG_DIR/.claude.json"
            # `auth` stays open so a wrong login can be replaced; an absent
            # oauthAccount (signed out, API key) is left to claude itself.
            if [ "''${1:-}" != auth ] && [ -r "$state" ]; then
              rc=0
              ${pkgs.jq}/bin/jq -e \
                --arg email ${lib.escapeShellArg (toString email)} \
                --arg org ${lib.escapeShellArg (toString orgUuid)} \
                '.oauthAccount == null
                  or (($email == "" or .oauthAccount.emailAddress == $email)
                    and ($org == "" or .oauthAccount.organizationUuid == $org))' \
                "$state" >/dev/null 2>&1 || rc=$?
              # rc 1 is a mismatch; parse errors (a write in flight) pass through.
              if [ "$rc" = 1 ]; then
                actual=$(${pkgs.jq}/bin/jq -r '.oauthAccount | "\(.emailAddress) (\(.organizationName), org \(.organizationUuid))"' "$state")
                echo "${profile.command}: $CLAUDE_CONFIG_DIR is signed in as $actual; expected ${want}." >&2
                echo "Fix: ${profile.command} auth logout && ${profile.command} auth login${
                  lib.optionalString (email != null) " --email ${email}"
                }" >&2
                exit 1
              fi
            fi
          '';

        mkWrapper =
          _: profile:
          pkgs.writeShellScriptBin profile.command ''
            set -euo pipefail
            export CLAUDE_CONFIG_DIR="$HOME/${profile.configDir}"
            ${mkAccountGuard profile}
            ${lib.concatStringsSep "\n" (
              lib.mapAttrsToList (k: v: ''export ${k}="$(${v})"'') profile.runtimeEnv
            )}
            exec ${pkgs.claude-code}/bin/claude "$@"
          '';

        ponytailEnabled = config.znix.claude.ponytail.enable or false;
        worklogEnabled = config.znix.claude.worklog.enable or false;

        mkNodeHook = configDir: script: {
          type = "command";
          command = ''${pkgs.nodejs}/bin/node "$HOME/${configDir}/hooks/${script}"'';
          timeout = 5;
        };

        mkPonytailHooks =
          profile:
          lib.optionalAttrs (profile.ponytail && ponytailEnabled) {
            SessionStart = [ { hooks = [ (mkNodeHook profile.configDir "ponytail-activate.js") ]; } ];
            UserPromptSubmit = [ { hooks = [ (mkNodeHook profile.configDir "ponytail-mode-tracker.js") ]; } ];
            SubagentStart = [ { hooks = [ (mkNodeHook profile.configDir "ponytail-subagent.js") ]; } ];
          };

        # worklog needs argv (the sources.json path), so it can't use the
        # zero-arg mkNodeHook helper — build the command inline.
        mkWorklogHooks =
          profile:
          lib.optionalAttrs (profile.worklog && worklogEnabled) {
            Stop = [
              {
                hooks = [
                  {
                    type = "command";
                    command = ''${pkgs.nodejs}/bin/node "$HOME/${profile.configDir}/hooks/worklog-record.js" "$HOME/${profile.configDir}/worklog-sources.json"'';
                    timeout = 5;
                  }
                ];
              }
            ];
          };

        defaultSettings = config.znix.claude.defaultSettings;

        mcpServers = config.znix.mcpServers;
        mcpServersFile = pkgs.writeText "claude-mcp-servers.json" (builtins.toJSON mcpServers);

        mkSettingsFile =
          name: profile:
          let
            effective = lib.recursiveUpdate defaultSettings profile.settings;
            base = effective.hooks or { };
            # Each addon contributes per-event hook lists; fold them onto the
            # base settings, concatenating where events overlap (e.g. a
            # SessionStart set in defaultSettings plus ponytail's).
            contributions = [
              (mkPonytailHooks profile)
              (mkWorklogHooks profile)
            ];
            addContribution = acc: c: acc // lib.mapAttrs (k: v: (acc.${k} or [ ]) ++ v) c;
            mergedHooks = lib.foldl' addContribution base contributions;
            finalSettings =
              (removeAttrs effective [ "hooks" ])
              // lib.optionalAttrs (mergedHooks != { }) { hooks = mergedHooks; }
              // lib.optionalAttrs (profile.theme != null) { theme = "custom:${name}"; }
              // lib.optionalAttrs (profile.account.orgUuid != null) {
                forceLoginMethod = "claudeai";
                forceLoginOrgUUID = profile.account.orgUuid;
              }
              // {
                statusLine = {
                  type = "command";
                  command = "bash ${config.home.homeDirectory}/${profile.configDir}/statusline-command.sh";
                  # Status-line events stop while the main session idles on background subagents; the timer keeps
                  # the saved rate limits fresh for the orchestrate-implementation watcher.
                  refreshInterval = 60;
                };
              };
          in
          pkgs.writeText "claude-${name}-settings.json" (builtins.toJSON finalSettings);

        # Enumerate entries in assets/<category>/, filtering excluded items.
        # Handles both foo.md files and foo/ bundle directories.
        mkCategoryFiles =
          profile: category:
          let
            dir = assetsRoot + "/${category}";
            excluded = profile.excludeAssets.${category};
            stem = n: lib.removeSuffix ".md" n;
            entries = builtins.readDir dir;
            filtered = lib.filterAttrs (n: _: !lib.elem (stem n) excluded) entries;
          in
          if !builtins.pathExists dir then
            { }
          else
            lib.mapAttrs' (
              entryName: _type:
              lib.nameValuePair "${profile.configDir}/${category}/${entryName}" {
                source = "${assetsStore}/${category}/${entryName}";
              }
            ) filtered;

        # Symlink skill bundles from the global and per-profile extraSkillRoots
        # into the profile's skills/, honouring the skills exclude list.
        mkExtraSkillFiles =
          profile:
          let
            excluded = profile.excludeAssets.skills;
            stem = n: lib.removeSuffix ".md" n;
            mkRoot =
              root:
              if !builtins.pathExists root then
                { }
              else
                let
                  store = skillRootStore root;
                in
                lib.mapAttrs' (
                  entryName: _type:
                  lib.nameValuePair "${profile.configDir}/skills/${entryName}" {
                    source = "${store}/${entryName}";
                  }
                ) (lib.filterAttrs (n: _: !lib.elem (stem n) excluded) (builtins.readDir root));
          in
          lib.foldl' (acc: root: acc // mkRoot root) { } (extraSkillRoots ++ profile.extraSkillRoots);

        # Package Claude-specific scripts as standalone executables on PATH.
        helperScripts =
          let
            dir = ./scripts;
            entries = removeAttrs (builtins.readDir dir) [
              "gh-renovate-triage"
              "gh-pr-unresolved-comments"
            ];
          in
          lib.mapAttrsToList (
            name: _type: pkgs.writeShellScriptBin name (builtins.readFile (dir + "/${name}"))
          ) entries;

        wrappers = lib.mapAttrsToList mkWrapper enabled;
        wrapperNames = lib.mapAttrsToList (_: p: p.command) enabled;
      in
      lib.mkMerge [
        {
          home.packages =
            lib.optional (!lib.elem "claude" wrapperNames) pkgs.claude-code ++ wrappers ++ helperScripts;
        }

        {
          home = {
            sessionVariables.KNOW_ROOT = knowRoot;

            file = lib.mkMerge (
              lib.mapAttrsToList (
                name: profile:
                (
                  {
                    "${profile.configDir}/CLAUDE.md".source = "${assetsStore}/AGENTS.md";
                    "${profile.configDir}/statusline-command.sh".source = "${assetsStore}/statusline-command.sh";
                    "${profile.configDir}/keybindings.json".source = keybindingsFile;
                  }
                  // lib.optionalAttrs (profile.theme != null) {
                    "${profile.configDir}/themes/${name}.json".text = builtins.toJSON (
                      { inherit name; } // profile.theme
                    );
                  }
                  // lib.optionalAttrs (lspServers != { }) {
                    "${profile.configDir}/skills/znix-lsp/.claude-plugin/plugin.json".source = lspPluginJson;
                  }
                )
                // mkCategoryFiles profile "skills"
                // mkExtraSkillFiles profile
                // mkCategoryFiles profile "agents"
                // mkCategoryFiles profile "commands"
              ) enabled
            );
            activation = lib.mkMerge (
              lib.mapAttrsToList (
                name: profile:
                let
                  settingsFile = mkSettingsFile name profile;
                in
                {
                  "copyClaudeSettings-${name}" = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
                    $DRY_RUN_CMD mkdir -p "$HOME/${profile.configDir}"
                    $DRY_RUN_CMD install -m 0644 ${settingsFile} "$HOME/${profile.configDir}/settings.json"
                  '';
                }
                // lib.optionalAttrs (mcpServers != { }) {
                  # .claude.json is Claude Code's own state file, so it can't be
                  # a symlink into the store — merge our servers into whatever
                  # is there.
                  "claudeMcpServers-${name}" = lib.hm.dag.entryAfter [ "copyClaudeSettings-${name}" ] ''
                    state="$HOME/${profile.configDir}/.claude.json"
                    tmp=$(mktemp)
                    # Second jq covers a missing or unparseable state file.
                    ${pkgs.jq}/bin/jq --slurpfile add ${mcpServersFile} \
                      '.mcpServers = ((.mcpServers // {}) + $add[0])' "$state" >"$tmp" 2>/dev/null \
                      || ${pkgs.jq}/bin/jq -n --slurpfile add ${mcpServersFile} '{ mcpServers: $add[0] }' >"$tmp"
                    $DRY_RUN_CMD install -m 0600 "$tmp" "$state"
                    rm -f "$tmp"
                  '';
                }
              ) enabled
            );
            persistence."/persist" = lib.mkIf (config.znix.impermanence.enable or false) {
              directories = lib.mapAttrsToList (_: profile: profile.configDir) enabled;
            };
          };
        }
      ];
  };
}
