{
  config,
  inputs,
  lib,
  ...
}:
{
  flake-file.inputs = {
    gke-kubeconfiger = {
      url = "github:Zebradil/gke-kubeconfiger";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    llm-agents.url = "github:numtide/llm-agents.nix";
    pr-autopilot = {
      url = "github:Zebradil/pr-autopilot";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    scry = {
      url = "github:Zebradil/scry";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    sklad = {
      url = "github:Zebradil/sklad";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    sofka = {
      url = "github:nklmilojevic/sofka";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    tree-sitter-queries.url = "github:zebradil/tree-sitter-queries";
    tree-sitter-test_highlights.url = "github:zebradil/tree-sitter-test_highlights";
    tree-sitter-ytt_annotation.url = "github:zebradil/tree-sitter-ytt_annotation";
  };

  # Permanent additions first, then the workaround overlay assembled from
  # modules/flake/workarounds/ — see docs/workarounds.md. Everything in the
  # latter is temporary and probed weekly for removal.
  flake.overlays.default = lib.composeManyExtensions [
    inputs.sofka.overlays.default
    inputs.tree-sitter-queries.overlays.default
    inputs.tree-sitter-test_highlights.overlays.default
    inputs.tree-sitter-ytt_annotation.overlays.default
    (
      final: _prev:
      let
        agents = inputs.llm-agents.packages.${final.stdenv.hostPlatform.system};
      in
      {
        inherit (agents) codex grok;
        # Darwin publishing builds with sandbox = true, which rejects __noChroot.
        claude-code = agents.claude-code.overrideAttrs { __noChroot = false; };
        # The version check needs /usr/share/icu, which the Darwin sandbox hides.
        opencode = agents.opencode.overrideAttrs (
          _: lib.optionalAttrs final.stdenv.hostPlatform.isDarwin { dontVersionCheck = true; }
        );
      }
    )
    (final: _prev: {
      inherit (inputs.gke-kubeconfiger.packages.${final.stdenv.hostPlatform.system}) gke-kubeconfiger;
      inherit (inputs.pr-autopilot.packages.${final.stdenv.hostPlatform.system}) pr-autopilot;
      scry = inputs.scry.packages.${final.stdenv.hostPlatform.system}.default;
      sklad = inputs.sklad.packages.${final.stdenv.hostPlatform.system}.default;
    })
    config.flake.overlays.workarounds
  ];

  # One instance per system for every host and home: packages are evaluated once
  # and shared, where an instance per configuration repeats them for each.
  flake.lib.pkgsFor = lib.genAttrs lib.systems.flakeExposed (
    system:
    import inputs.nixpkgs {
      inherit system;
      overlays = [ inputs.self.overlays.default ];
      config.allowUnfree = true;
    }
  );
}
