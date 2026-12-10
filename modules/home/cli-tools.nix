_: {
  flake.modules.homeManager.cli-tools =
    { pkgs, ... }:
    let
      ghRenovateTriage = pkgs.writeShellApplication {
        name = "gh-renovate-triage";
        runtimeInputs = with pkgs; [
          coreutils
          gh
          gnugrep
          jq
        ];
        text = builtins.readFile ./cli-tools/gh-renovate-triage;
      };
      ghPrUnresolvedComments = pkgs.writeShellApplication {
        name = "gh-pr-unresolved-comments";
        runtimeInputs = with pkgs; [
          coreutils
          gh
          jq
        ];
        text = builtins.readFile ./cli-tools/gh-pr-unresolved-comments;
      };
    in
    {
      home.packages = with pkgs; [
        # Desktop apps
        alacritty
        keepassxc

        # Desktop-CLI integrations
        tridactyl-native

        # CLI apps
        bat
        broot
        delta
        diffnav
        difftastic
        htop
        jnv
        lazygit
        sofka
        tmux

        # CLI tools
        bashInteractive
        comma
        coreutils
        curl
        dix
        duf
        eza
        fd
        formatjson5
        gh
        ghPrUnresolvedComments
        ghRenovateTriage
        git
        gnused
        inetutils
        jq
        kubectl
        moreutils
        ncdu
        nh
        nix-diff
        nmap
        nodejs
        pciutils
        pr-autopilot
        rage
        rancher
        repgrep
        ripgrep
        rsync
        scry
        sd
        sklad
        sops
        terraform
        usbutils
        watchexec
        wget
        yq-go
        yt-dlp

        # Notshoot
        doggo
        ldns # provides drill
        bind # provides dig, host and nslookup

        # Languages
        go
        go-tools
        gofumpt
        golangci-lint
        gopls

        nil
        nixd
        nixfmt
        nixfmt-tree

        python3

        rustup

        uv

        # Shell
        zsh-completions
      ];
    };
}
