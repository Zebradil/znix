# Guest side of an agent-box VM: an unprivileged `agent` user running a
# Claude Code Remote Control server. Instantiated per profile by
# daddy-agent-box (agent-box.nix), which passes `vm` through specialArgs.
{
  config,
  lib,
  pkgs,
  inputs,
  vm,
  ...
}:
let
  # The task repository sessions start in; agents change into sibling repos
  # under ~/code from there.
  workdir = "/home/agent/code/github.com/zebradil/know";
  claudeConfigDir = "/home/agent/.config/personal-claude";
  githubTokenFile = "/run/agent-box/github-token";
  ownerKeys = lib.splitString "\n" (lib.fileContents ../../users/zebradil/ssh.pub);
in
{
  imports = [
    inputs.microvm.nixosModules.microvm
    inputs.self.modules.nixos.home-manager
    # Declares home.persistence, which the claude home module always sets.
    inputs.self.modules.nixos.impermanence
  ];

  microvm = {
    hypervisor = "cloud-hypervisor";
    inherit (vm) vcpu mem;
    # Sizes are ceilings: free page reporting hands unused guest pages back
    # to daddy.
    balloon = true;
    vsock.cid = vm.cid;
    interfaces = [
      {
        type = "tap";
        inherit (vm) id mac;
      }
    ];
    shares = [
      {
        proto = "virtiofs";
        tag = "ro-store";
        source = "/nix/store";
        mountPoint = "/nix/.ro-store";
        # virtiofsd runs as root on daddy: without --readonly, root in the VM
        # could rewrite daddy's own store. The overlay's lower layer only reads.
        readOnly = true;
      }
      {
        # daddy renews the GitHub token here every 30 minutes.
        proto = "virtiofs";
        tag = "agent-box";
        source = vm.shareDir;
        mountPoint = "/run/agent-box";
        readOnly = true;
      }
    ];
    # Relative images live in /var/lib/microvms/<name> on daddy's SSD.
    volumes = [
      {
        image = "home.img";
        mountPoint = "/home";
        size = 48 * 1024;
      }
      {
        # sshd host keys; the root filesystem is rebuilt every boot.
        image = "var-lib.img";
        mountPoint = "/var/lib";
        size = 2 * 1024;
      }
      {
        # The Nix database forgets this layer on reboot, so daddy deletes the
        # image before every start (see agent-box.nix).
        image = "nix-store-overlay.img";
        mountPoint = config.microvm.writableStoreOverlay;
        size = 32 * 1024;
      }
    ];
    writableStoreOverlay = "/nix/.rw-store";
  };

  # NixOS activation creates home directories and /var/lib/nixos (the uid
  # map) before systemd mounts filesystems; mounted late, the volumes would
  # hide both behind empty filesystems.
  fileSystems."/home".neededForBoot = true;
  fileSystems."/var/lib".neededForBoot = true;

  networking = {
    hostName = vm.name;
    useNetworkd = true;
    useDHCP = false;
    # Only the owner, through daddy (ssh -J daddy agent@<address>).
    firewall.allowedTCPPorts = [ 22 ];
  };
  systemd.network.networks."10-uplink" = {
    matchConfig.MACAddress = vm.mac;
    address = [ "${vm.address}/32" ];
    routes = [
      {
        Destination = "${vm.hostAddress}/32";
        GatewayOnLink = true;
      }
      {
        Destination = "0.0.0.0/0";
        Gateway = vm.hostAddress;
        GatewayOnLink = true;
      }
    ];
    # daddy's dnsmasq, which logs every query.
    networkConfig.DNS = [ vm.hostAddress ];
  };

  services.openssh = {
    enable = true;
    hostKeys = [
      {
        path = "/var/lib/ssh/ssh_host_ed25519_key";
        type = "ed25519";
      }
    ];
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "prohibit-password";
    };
  };

  users.mutableUsers = false;
  # The owner signs in as agent for the claude.ai login and repo clones, and
  # as root for maintenance. agent itself has no sudo.
  users.users.root.openssh.authorizedKeys.keys = ownerKeys;
  users.users.agent = {
    isNormalUser = true;
    openssh.authorizedKeys.keys = ownerKeys;
  };

  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    # kasha's LAN box is unreachable from the VM, so only the public caches.
    substituters = [ "https://znix.zebradil.dev" ];
    trusted-public-keys = [ "znix.zebradil.dev:nvr0OQFRddbHGopQbyLbLXQnntFBDKp23tqQq+msppw=" ];
    connect-timeout = 5;
  };

  # The token rotates hourly, so git and gh read it on every call instead of
  # from an environment variable set once per session.
  programs.git = {
    enable = true;
    config = {
      credential."https://github.com".helper =
        "!f() { test \"$1\" = get && echo username=x-access-token && echo \"password=$(cat ${githubTokenFile})\"; }; f";
      # SSH has no key here; repos cloned by SSH URL go through the token too.
      url."https://github.com/".insteadOf = "git@github.com:";
      user = {
        name = "zebradil-agent-box[bot]";
        email = "364200553+zebradil-agent-box[bot]@users.noreply.github.com";
      };
    };
  };

  environment.systemPackages = with pkgs; [
    curl
    fd
    (callPackage ../../home/grafana-sandbox/_package.nix {
      env.GRAFANA_SANDBOX_API = "http://${vm.hostAddress}:${toString vm.grafanaProxyPort}";
    })
    (writeShellScriptBin "gh" ''
      GH_TOKEN=$(cat ${githubTokenFile})
      export GH_TOKEN
      exec ${lib.getExe gh} "$@"
    '')
    jq
    # SSH forwards the client's TERM.
    kitty.terminfo
    ripgrep
    sklad
    tmux
  ];

  home-manager = {
    useGlobalPkgs = true;
    useUserPackages = true;
    users.agent = {
      imports = with inputs.self.modules.homeManager; [
        claude-options
        claude
        claude-ponytail-options
        claude-ponytail
        codex
        lsp
      ];
      home.stateVersion = "26.11";
      # The default Atlassian server is the owner's work tool; the VM gets no MCP servers.
      znix.mcpServers = lib.mkForce { };
      znix.claude = {
        ponytail.enable = true;
        profiles.personal = inputs.self.lib.claude.mkPersonalProfile {
          settings.permissions.defaultMode = vm.permissionMode;
        };
      };
    };
  };

  # Remote Control needs a claude.ai login (setup-token cannot do it) and a
  # trusted workdir. The owner signs in once and clones `know`; until then the
  # conditions skip the unit instead of restart-looping it. Start it by hand
  # after the first sign-in.
  systemd.services.claude-remote-control = {
    description = "Claude Code Remote Control server (${vm.name})";
    wantedBy = [ "multi-user.target" ];
    # home-manager-agent writes settings.json and the CLAUDE.md, skills and
    # hooks links the server reads at start.
    after = [
      "network-online.target"
      "home-manager-agent.service"
    ];
    wants = [
      "network-online.target"
      "home-manager-agent.service"
    ];
    unitConfig = {
      ConditionPathIsDirectory = "${workdir}/.git";
      ConditionPathExists = "${claudeConfigDir}/.credentials.json";
    };
    environment = {
      # Claude's Bash tool inherits this PATH.
      PATH = lib.mkForce "/etc/profiles/per-user/agent/bin:/run/current-system/sw/bin";
      # home.sessionVariables reach login shells only; the pkb-* helpers
      # otherwise fall back to the owner's laptop path.
      KNOW_ROOT = workdir;
    };
    serviceConfig = {
      User = "agent";
      Group = "users";
      WorkingDirectory = workdir;
      # Without a terminal, the server exits on its two first-run prompts:
      # "Workspace not trusted" and "Enable Remote Control?" (answered y once,
      # it stores remoteDialogSeen). Deploying this unit is that answer.
      # .claude.json also holds the login, so an unreadable file fails the
      # start instead of being replaced.
      ExecStartPre = pkgs.writeShellScript "claude-trust-workdir" ''
        set -euo pipefail
        state=${claudeConfigDir}/.claude.json
        tmp=$(mktemp "$state.XXXXXX")
        trap 'rm -f "$tmp"' EXIT
        if [ -s "$state" ]; then
          ${lib.getExe pkgs.jq} --arg p ${workdir} \
            '.remoteDialogSeen = true | .projects[$p] = ((.projects[$p] // {}) + {hasTrustDialogAccepted: true})' \
            "$state" >"$tmp"
        else
          ${lib.getExe pkgs.jq} -n --arg p ${workdir} '{remoteDialogSeen: true, projects: {($p): {hasTrustDialogAccepted: true}}}' >"$tmp"
        fi
        chmod 0600 "$tmp"
        mv -f "$tmp" "$state"
      '';
      # The guest journal lives in RAM, and the server's status block would
      # fill it at about a line a second.
      ExecStart = pkgs.writeShellScript "claude-remote-control" ''
        set -o pipefail
        /etc/profiles/per-user/agent/bin/claude remote-control --spawn same-dir --name ${vm.name} 2>&1 \
          | ${lib.getExe pkgs.gawk} -f ${./_agent-box-rc-log.awk}
      '';
      # The server exits after about 10 minutes without network.
      Restart = "always";
      RestartSec = 30;
    };
  };

  system.stateVersion = "26.11";
}
