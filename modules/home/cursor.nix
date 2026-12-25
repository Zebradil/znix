{ inputs, ... }:
{
  flake.modules.homeManager.cursor =
    {
      lib,
      config,
      pkgs,
      ...
    }:
    let
      cfg = config.znix.cursor;
      assetsRoot = config.znix.claude.assetsRoot;
      extraSkillRoots = config.znix.claude.extraSkillRoots;
      ponytailRoot = inputs.self + "/vendor/ponytail";
      # Store copies back the symlink targets only; eval-time
      # readDir/pathExists/readFile go through the root strings, whose context
      # is the flake source and thus always valid. A builtins.path copy is only
      # dry-run computed under `nix flake check --no-build` (read-only store),
      # so reading it fails with "path '...' is not valid".
      assetsStore = builtins.path {
        path = assetsRoot;
        name = "znix-ai-assets";
      };
      ponytailStore = builtins.path {
        path = ponytailRoot;
        name = "znix-vendor-ponytail";
      };
      skillRootStore =
        root:
        builtins.path {
          path = root;
          name = "znix-skills-${builtins.unsafeDiscardStringContext (baseNameOf root)}";
        };
      pluginDir = ".cursor/plugins/local/znix";

      mkSkillFiles =
        srcDir: srcStore: excluded:
        lib.optionalAttrs (builtins.pathExists srcDir) (
          lib.mapAttrs'
            (
              name: type:
              lib.nameValuePair ".cursor/skills/${name}" {
                source = "${srcStore}/${name}";
              }
            )
            (
              lib.filterAttrs (name: type: type == "directory" && !lib.elem name excluded) (
                builtins.readDir srcDir
              )
            )
        );

      mkCursorMd =
        src:
        let
          name = builtins.unsafeDiscardStringContext (baseNameOf src);
          file = builtins.path {
            path = src;
            inherit name;
          };
        in
        pkgs.runCommand "cursor-${name}" { } ''
          ${pkgs.gnused}/bin/sed -E -e '/^(mode|tools|model|allowed-tools):/d' -e 's/ \(Task tool\)//' ${file} > $out
        '';

      pluginManifest = pkgs.writeText "znix-cursor-plugin.json" (
        builtins.toJSON {
          name = "znix";
          version = "0.1.0";
          displayName = "znix";
          description = "Shared znix agent configuration";
        }
      );
      instructionsRule = pkgs.writeText "znix-cursor-instructions.mdc" ''
        ---
        description: Shared znix agent instructions
        alwaysApply: true
        ---

        ${builtins.readFile (assetsRoot + "/AGENTS.md")}
      '';
      # Same servers as the Claude profiles, in Cursor's mcp.json schema: no
      # `type`, and static OAuth credentials live under `auth` with SCREAMING
      # keys. Cursor's redirect URIs are fixed (http://localhost:8787/callback
      # for the desktop app, https://www.cursor.com/agents/mcp/oauth/callback
      # for web), so a callbackPort has nothing to map onto here.
      mcpServers = config.znix.mcpServers or { };
      mkCursorMcp =
        srv:
        {
          inherit (srv) url;
        }
        // lib.optionalAttrs (srv ? headers) { inherit (srv) headers; }
        // lib.optionalAttrs (srv ? oauth) { auth.CLIENT_ID = srv.oauth.clientId; };
      mcpServersFile = pkgs.writeText "cursor-mcp-servers.json" (
        builtins.toJSON (lib.mapAttrs (_: mkCursorMcp) mcpServers)
      );

      # Copy just this file into the store: embedding a subpath of assetsRoot
      # would pin the whole flake source. Wrap PATH so Cursor's spawn (no login
      # shell) still finds jq and git.
      znixStatusline = builtins.path {
        path = assetsRoot + "/statusline-command.sh";
        name = "znix-statusline-command.sh";
      };
      statusline = pkgs.writeShellScript "cursor-statusline" ''
        export PATH="${
          lib.makeBinPath [
            pkgs.git
            pkgs.jq
          ]
        }:$PATH"
        exec ${pkgs.bash}/bin/bash ${znixStatusline}
      '';
    in
    {
      options.znix.cursor = {
        enable = lib.mkEnableOption "Cursor agent configuration";
        installDesktopApp = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Whether to install the Cursor desktop app.";
        };
      };

      config = lib.mkIf cfg.enable {
        home.packages = lib.optionals cfg.installDesktopApp [ pkgs.code-cursor ] ++ [
          pkgs.grok
        ];

        home.file = lib.mkMerge [
          (mkSkillFiles (assetsRoot + "/skills") "${assetsStore}/skills" [
            "save-convo"
            "save-note"
            "standup"
            "weekly"
            "kick-pr-copilot"
          ])
          (lib.mkMerge (map (root: mkSkillFiles root (skillRootStore root) [ ]) extraSkillRoots))
          (mkSkillFiles (ponytailRoot + "/skills") "${ponytailStore}/skills" [ ])
          {
            "${pluginDir}/.cursor-plugin/plugin.json".source = pluginManifest;
            "${pluginDir}/rules/znix.mdc".source = instructionsRule;
            "${pluginDir}/rules/ponytail.mdc".source = "${ponytailStore}/.cursor/rules/ponytail.mdc";
            "${pluginDir}/agents/renovate-red.md".source = mkCursorMd (assetsRoot + "/agents/renovate-red.md");
            "${pluginDir}/commands/renovate-sweep.md".source = mkCursorMd (
              assetsRoot + "/commands/renovate-sweep.md"
            );
            ".cursor/statusline-command.sh".source = statusline;
            # Grok ignores a plugin's rules, and its --plugin-dir flag breaks
            # subcommands such as `login`, so give it the plugin's content at
            # paths it scans. Linking the directory covers rules other modules add.
            ".cursor/rules".source =
              config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/${pluginDir}/rules";
            ".grok/agents/renovate-red.md".source = mkCursorMd (assetsRoot + "/agents/renovate-red.md");
            ".grok/commands/renovate-sweep.md".source = mkCursorMd (assetsRoot + "/commands/renovate-sweep.md");
          }
        ];

        # cli-config.json is Cursor-owned (auth, model picker). Merge only
        # statusLine so a home switch keeps pointing at the wrapped script.
        home.activation.cursorStatusLine = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
          cfg="$HOME/.cursor/cli-config.json"
          cmd="$HOME/.cursor/statusline-command.sh"
          if [[ -f "$cfg" ]]; then
            if current=$(${pkgs.jq}/bin/jq -r '.statusLine.command // empty' "$cfg" 2>/dev/null); then
              if [[ "$current" != "$cmd" ]]; then
                echo "setting Cursor CLI statusLine.command to $cmd"
                if [[ ! -v DRY_RUN ]]; then
                  tmp=$(mktemp)
                  ${pkgs.jq}/bin/jq --arg cmd "$cmd" \
                    '.statusLine = {type: "command", command: $cmd}' "$cfg" > "$tmp"
                  mv "$tmp" "$cfg"
                fi
              fi
            else
              echo "skipping Cursor statusLine merge: $cfg is not valid JSON"
            fi
          fi
        '';

        # mcp.json is Cursor-owned too (the UI adds servers to it), so merge
        # only the keys Nix knows about. Dropping one from Nix leaves it behind.
        home.activation.cursorMcpServers = lib.mkIf (mcpServers != { }) (
          lib.hm.dag.entryAfter [ "writeBoundary" ] ''
            mcp="$HOME/.cursor/mcp.json"
            tmp=$(mktemp)
            # Second jq covers a missing or unparseable mcp.json.
            ${pkgs.jq}/bin/jq --slurpfile add ${mcpServersFile} \
              '.mcpServers = ((.mcpServers // {}) + $add[0])' "$mcp" >"$tmp" 2>/dev/null \
              || ${pkgs.jq}/bin/jq -n --slurpfile add ${mcpServersFile} '{ mcpServers: $add[0] }' >"$tmp"
            $DRY_RUN_CMD mkdir -p "$HOME/.cursor"
            $DRY_RUN_CMD install -m 0644 "$tmp" "$mcp"
            rm -f "$tmp"
          ''
        );

        home.persistence."/persist" = lib.mkIf (config.znix.impermanence.enable or false) {
          directories = [
            ".cursor"
            ".grok"
          ];
        };
      };
    };
}
