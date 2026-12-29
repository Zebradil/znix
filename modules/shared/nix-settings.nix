{ inputs, self, ... }:
let
  # "nixpkgs" is intentionally excluded: each NixOS system already
  # self-registers its own nixpkgs flake (nixpkgs-flake.nix). Overriding it
  # here would conflict for hosts that pin a different nixpkgs (e.g. tuxedo),
  # and the self-registered value is the correct one anyway.
  flakeInputs = inputs.nixpkgs.lib.filterAttrs (
    n: v: n != "self" && n != "nixpkgs" && inputs.nixpkgs.lib.isType "flake" v
  ) inputs;

  # Prebuilt llm-agents.nix packages (claude-code, codex, grok, opencode).
  # claude-code sets __noChroot on darwin, so a sandboxed Nix can only
  # substitute it.
  llmAgentsCache = {
    substituters = [ "https://cache.numtide.com?priority=60" ];
    trusted-public-keys = [
      "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g="
    ];
  };

  # Shared nix settings values, reusable across platforms. Complete on purpose:
  # darwin, downstream flakes and the CI runner image all handle agent packages.
  # NixOS hosts get llmAgentsCache only by importing `llm-agents-cache`.
  nixSettings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    warn-dirty = false;
    # Full list (not extra-substituters): Determinate writes nix.custom.conf
    # alphabetically, placing any extra-substituters above its own plain
    # `substituters = cache.nixos.org`, which then overwrites the list and drops
    # our caches. A plain substituters assignment has no such ordering hazard.
    substituters = [
      "https://cache.nixos.org/"
      # Explicitly prioritize LAN cache over remote one with priority parameters.
      "https://znix.zebradil.dev?priority=50"
      "https://kasha.lan.zebradil.dev?priority=10"
    ]
    ++ llmAgentsCache.substituters;
    # Full list (not extra-trusted-public-keys), same reason as substituters above
    trusted-public-keys = [
      "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
      "znix.zebradil.dev:nvr0OQFRddbHGopQbyLbLXQnntFBDKp23tqQq+msppw="
      # kasha's CI signs its published builds with its own key, so hosts can
      # substitute kasha instead of building it.
      "kasha-ci-1:KNW/sz+Zz800U/IFZ38vH5rvlHtM3Fb0Q/wmDJquG+U="
    ]
    ++ llmAgentsCache.trusted-public-keys;
    # Bounds the off-LAN tax: the box connection fails this fast on roaming
    # hosts before nix tries the next substituter.
    connect-timeout = 5;
  };

  nixosModule =
    { config, lib, ... }:
    let
      usingDeterminate = config.determinate.enable or false;
      # False for a host on another nixpkgs, and under colmena's makeHive, which
      # leaves the source unset: those build their own instance.
      onSharedNixpkgs = config.nixpkgs.flake.source == inputs.nixpkgs.outPath;
      # NixOS's own nix module adds cache.nixos.org and its key (Determinate
      # hosts included); repeating them here would list both twice.
      withoutNixosDefaults = lib.subtractLists [
        "https://cache.nixos.org/"
        "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
      ];
    in
    {
      # With `pkgs` set, NixOS still appends a host's `nixpkgs.overlays` but
      # rejects `nixpkgs.config` with an assertion.
      nixpkgs = lib.mkMerge [
        (lib.mkIf onSharedNixpkgs {
          pkgs = self.lib.pkgsFor.${config.nixpkgs.hostPlatform.system};
        })
        (lib.mkIf (!onSharedNixpkgs) {
          config.allowUnfree = true;
          overlays = [ self.overlays.default ];
        })
      ];

      # The manual renders every NixOS option, again for each host. Package man
      # pages stay.
      documentation.nixos.enable = false;

      nix = lib.mkMerge [
        {
          # Always pin flake registry and nixPath regardless of Nix manager
          registry = lib.mapAttrs (_: flake: { inherit flake; }) flakeInputs;
          # This definition replaces the NixOS default, which is where the nixpkgs
          # entry would come from.
          nixPath = [
            "nixpkgs=flake:nixpkgs"
          ]
          ++ lib.mapAttrsToList (n: _: "${n}=flake:${n}") flakeInputs;
        }
        {
          # Always apply cache settings: on Determinate NixOS, nix.settings routes
          # to /etc/nix/nix.custom.conf which is included by Determinate Nixd.
          settings = {
            inherit (nixSettings) connect-timeout warn-dirty;
            substituters = withoutNixosDefaults (
              lib.subtractLists llmAgentsCache.substituters nixSettings.substituters
            );
            trusted-public-keys = withoutNixosDefaults (
              lib.subtractLists llmAgentsCache.trusted-public-keys nixSettings.trusted-public-keys
            );
          };
        }
        (lib.mkIf (!usingDeterminate) {
          enable = true;
          settings = {
            inherit (nixSettings) experimental-features;
            auto-optimise-store = lib.mkDefault true;
            flake-registry = "";
            trusted-users = [
              "root"
              "@wheel"
            ];
          };
          gc = {
            automatic = true;
            options = "--delete-older-than 7d";
          };
        })
      ];
    };

  # Determinate Nix manages nix.enable/settings/gc on both Darwin and NixOS
  darwinModule = {
    nixpkgs = {
      config.allowUnfree = true;
      overlays = [ self.overlays.default ];
    };

    # Cache settings (Determinate routes nix.settings to nix.custom.conf).
    # trusted-public-keys is required, not optional: the box and remote serve
    # znix-signed paths, which fail verification without the key trusted.
    nix.settings = {
      inherit (nixSettings) substituters trusted-public-keys connect-timeout;
    };
  };
in
{
  flake = {
    lib.nixSettings = nixSettings;
    modules.nixos.nix-settings = nixosModule;
    modules.nixos.llm-agents-cache.nix.settings = llmAgentsCache;
    modules.darwin.nix-settings = darwinModule;
  };
}
