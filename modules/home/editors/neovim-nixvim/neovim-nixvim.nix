{ inputs, ... }:
{
  flake-file.inputs = {
    nixvim = {
      url = "github:nix-community/nixvim";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  flake.modules.homeManager.neovim-nixvim =
    {
      pkgs,
      lib,
      config,
      ...
    }:
    {
      imports = [ inputs.nixvim.homeModules.nixvim ];

      config = lib.mkMerge [
        {
          programs.nixvim = import ./_config { inherit pkgs inputs lib; };
          home.packages = [ pkgs.tree-sitter ];
        }
        {
          programs.nixvim = {
            nixpkgs.useGlobalPackages = true;
            # The man page renders every nixvim option, about a tenth of the
            # evaluation of all checks.
            enableMan = false;
          };
        }
        (lib.mkIf config.znix.impermanence.enable {
          home.persistence."/persist".directories = [ ".config/github-copilot" ];
        })
      ];
    };
}
