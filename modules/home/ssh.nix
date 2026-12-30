{ config, ... }:
let
  inherit (config.flake.lib) sshHosts sshTailnetMatch;
in
{
  flake.modules.homeManager.ssh =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      knownHosts = pkgs.writeText "homelab-known-hosts" (
        lib.concatLines (lib.mapAttrsToList (name: h: "${name} ${h.hostKey}") sshHosts)
      );

      base = {
        programs.ssh = {
          enable = true;
          enableDefaultConfig = false;
          includes = [
            "~/.orbstack/ssh/config"
            "conf.d/*"
          ];
          # An mDNS name of a host that is off never resolves; without a
          # bound, ssh (and colmena through it) waits for minutes.
          settings."*.local".ConnectTimeout = 10;
        };
      };
      impermanence = lib.mkIf (config.znix.impermanence.enable or false) {
        programs.ssh.extraConfig = ''
          UserKnownHostsFile /persist${config.home.homeDirectory}/.ssh/known_hosts
        '';
      };
      # `ssh <host>` goes over the tailnet while the host answers there and
      # over the LAN otherwise, so it works away from home and at home while
      # Tailscale is down. Tailnet IPs rather than names: the ts.zebradil.dev
      # wildcard resolves an unpublished host to junior.
      homelab = lib.mkIf config.znix.ssh.homelab.enable {
        programs.ssh.settings =
          lib.concatMapAttrs (name: h: {
            "${name}-tailnet" = lib.hm.dag.entryBefore [ name ] {
              header = sshTailnetMatch pkgs name h;
              HostName = h.tailnet;
            };
            ${name} = {
              HostName = h.lan;
              User = "suok";
              # One pinned key for both paths. The writable known_hosts is
              # ignored, so only the pinned key passes and nothing prompts.
              HostKeyAlias = name;
              GlobalKnownHostsFile = "${knownHosts}";
              UserKnownHostsFile = "/dev/null";
              StrictHostKeyChecking = "yes";
            };
          }) sshHosts
          // {
            # The agent-rw microVM on daddy (modules/hosts/daddy/agent-box.nix),
            # a git remote for branches its App token cannot push, such as
            # workflow changes. Its host key lives on the VM's volume and is in
            # no repo, so the first connection learns it.
            agent-rw = {
              HostName = "10.77.0.2";
              User = "agent";
              ProxyJump = "daddy";
              HostKeyAlias = "agent-rw";
              StrictHostKeyChecking = "accept-new";
            };
          };
      };
    in
    {
      options.znix.ssh.homelab.enable =
        lib.mkEnableOption "ssh aliases for the homelab hosts, reached over the tailnet or the LAN";

      config = lib.mkMerge [
        base
        impermanence
        homelab
      ];
    };
}
