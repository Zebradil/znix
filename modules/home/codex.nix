{ inputs, ... }:
{
  flake.modules.homeManager.codex =
    {
      lib,
      config,
      pkgs,
      isDarwin,
      ...
    }:
    let
      profiles = config.znix.claude.profiles or { };
      personal = profiles.personal or null;
      # Mirror the `personal` Claude profile into Codex's single global config
      # dir (~/.codex), the same way modules/home/opencode does.
      codexEnable = personal != null && personal.enable;
      ponytailOn = (config.znix.claude.ponytail.enable or false) && personal != null && personal.ponytail;
      assetsRoot = config.znix.claude.assetsRoot;
      extraSkillRoots = config.znix.claude.extraSkillRoots or [ ];
      ponytailRoot = inputs.self + "/vendor/ponytail";

      # Store copies back the symlink targets only; eval-time readDir/pathExists
      # go through the root paths, whose context is the flake source and thus
      # always valid under `nix flake check --no-build`.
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

      # $CODEX_HOME/skills, not ~/.agents/skills: opencode and Cursor scan the
      # latter too, so every skill would show twice there and Cursor would
      # bypass its own exclusion list. Loose files (_pkb-routing.md) ride
      # along for the skills' relative references.
      mkSkillEntries =
        srcDir: srcStore:
        lib.optionalAttrs (builtins.pathExists srcDir) (
          lib.mapAttrs' (
            name: _: lib.nameValuePair ".codex/skills/${name}" { source = "${srcStore}/${name}"; }
          ) (builtins.readDir srcDir)
        );

      # Same servers as the Claude profiles, in Codex's `mcp_servers` schema.
      # Codex mints a random callback path per server unless one is pinned;
      # pinning opencode's loopback URI reuses the redirect already registered
      # on static OAuth clients (any port, RFC 8252 §7.3), so callbackPort,
      # which targets Claude Code's `localhost` URI, is dropped.
      mcpServers = config.znix.mcpServers or { };
      mkCodexMcp =
        srv:
        {
          inherit (srv) url;
        }
        // lib.optionalAttrs (srv ? oauth) {
          oauth = {
            client_id = srv.oauth.clientId;
            callback_url = "http://127.0.0.1/mcp/oauth/callback";
          };
        }
        // lib.optionalAttrs (srv ? headers) { http_headers = srv.headers; };

      # Enter inserts a newline; cmd+enter (Darwin) or ctrl+enter sends.
      # Matches the Claude Code and opencode binds.
      nixSettings = {
        sandbox_mode = "workspace-write";
        approval_policy = "on-request";
        approvals_reviewer = "auto_review";

        tui.keymap = {
          global.submit = if isDarwin then "super-enter" else "ctrl-enter";
          editor.insert_newline = "enter";
        };
      }
      // lib.optionalAttrs (mcpServers != { }) { mcp_servers = lib.mapAttrs (_: mkCodexMcp) mcpServers; };
      nixSettingsFile = pkgs.writeText "codex-settings.json" (builtins.toJSON nixSettings);

      # Hooks run outside a Codex plugin, so set the PLUGIN_DATA that ponytail
      # uses both to detect Codex (its hook output schema) and as its state dir.
      ponytailHook = pkgs.writeShellScript "codex-ponytail-hook" ''
        export PLUGIN_DATA="$HOME/.codex"
        exec ${pkgs.nodejs}/bin/node ${ponytailStore}/hooks/"$1"
      '';
      mkHook = script: {
        hooks = [
          {
            type = "command";
            command = "${ponytailHook} ${script}";
            timeout = 15;
          }
        ];
      };
      hooksFile = pkgs.writeText "codex-hooks.json" (
        builtins.toJSON {
          hooks = {
            SessionStart = [
              ((mkHook "ponytail-activate.js") // { matcher = "startup|resume|clear|compact"; })
            ];
            SubagentStart = [ (mkHook "ponytail-subagent.js") ];
            UserPromptSubmit = [ (mkHook "ponytail-mode-tracker.js") ];
          };
        }
      );
    in
    lib.mkMerge [
      { home.packages = [ pkgs.codex ]; }

      (lib.mkIf (config.znix.impermanence.enable or false) {
        home.persistence."/persist".directories = [ ".codex" ];
      })

      (lib.mkIf codexEnable {
        home.file = lib.mkMerge [
          (mkSkillEntries (assetsRoot + "/skills") "${assetsStore}/skills")
          (lib.mkMerge (map (root: mkSkillEntries root (skillRootStore root)) extraSkillRoots))
          (lib.mkIf ponytailOn (mkSkillEntries (ponytailRoot + "/skills") "${ponytailStore}/skills"))
          (lib.mkIf ponytailOn { ".codex/hooks.json".source = hooksFile; })
          { ".codex/AGENTS.md".source = "${assetsStore}/AGENTS.md"; }
        ];

        # config.toml is Codex-owned too (project trust, /model, notices), so
        # deep-merge only the keys Nix knows about. Dropping one from Nix
        # leaves it behind.
        home.activation.codexSettings = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
          cfg="$HOME/.codex/config.toml"
          cur=$(mktemp)
          new=$(mktemp)
          if [[ ! -f "$cfg" ]]; then
            echo '{}' >"$cur"
          elif ! ${pkgs.remarshal}/bin/toml2json "$cfg" >"$cur"; then
            echo "skipping Codex settings merge: $cfg is not valid TOML"
            : >"$cur"
          fi
          if [[ -s "$cur" ]]; then
            ${pkgs.jq}/bin/jq -s '.[0] * .[1]' "$cur" ${nixSettingsFile} \
              | ${pkgs.remarshal}/bin/json2toml >"$new"
            $DRY_RUN_CMD mkdir -p "$HOME/.codex"
            $DRY_RUN_CMD install -m 0600 "$new" "$cfg"
          fi
          rm -f "$cur" "$new"
        '';
      })
    ];
}
