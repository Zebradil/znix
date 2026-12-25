{ inputs, ... }:
{
  flake-file.inputs.microvm = {
    url = "github:microvm-nix/microvm.nix";
    inputs.nixpkgs.follows = "nixpkgs";
  };

  # Agent box: microVMs that run AI coding agents unattended, one VM per
  # permission profile. Root inside a VM is not root here; the VM reaches the
  # internet but not the LAN, the tailnet or daddy itself, except DNS to
  # daddy, ICMP to the LAN, the k3s API (see the egress chain) and dashboard
  # drafts in Grafana through a proxy on daddy.
  flake.modules.nixos.daddy-agent-box =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      # Routed, not bridged: each VM has its own tap and a /32, so VMs share no
      # Ethernet segment (no ARP or MAC spoofing between them).
      subnet = "10.77.0.0/24";
      hostAddress = "10.77.0.1";
      vms = {
        agent-rw = {
          id = "vm-agent-rw";
          mac = "02:00:00:4d:00:02";
          address = "10.77.0.2";
          # vsock lets cloud-hypervisor report readiness to systemd; unique per VM.
          cid = 3;
          vcpu = 4;
          mem = 8 * 1024;
          # The VM is the boundary for rw.
          permissionMode = "bypassPermissions";
          # Narrowed at mint time; never above what the App was granted.
          # No `workflows`: a workflow edit could dump the repos' CI secrets.
          githubPermissions = {
            contents = "write";
            pull_requests = "write";
            issues = "write";
            actions = "read";
            checks = "read";
            statuses = "read";
            metadata = "read";
          };
        };
      };
      lanUplink = "enp6s0";
      k3sApi = "192.168.0.100";
      grafanaProxyPort = 3000;

      # GitHub App zebradil-agent-box, owned by Zebradil and installed on the
      # repos agents may touch. Its key stays here: inside a VM it would mint
      # tokens with every right the App has.
      github = {
        clientId = "Iv23lidfZ1DYXJOAMumm";
        installationId = "188448214";
      };
      # Per-VM read-only virtiofs share that carries the current token.
      shareDir = name: "/run/agent-box/${name}";

      # Installation tokens live one hour; the timer renews every 30 minutes.
      githubToken = pkgs.writeShellApplication {
        name = "agent-box-github-token";
        runtimeInputs = with pkgs; [
          coreutils
          curl
          jq
          openssl
        ];
        text = ''
          b64url() { base64 -w0 | tr '+/' '-_' | tr -d '='; }
          now=$(date +%s)
          header=$(printf '{"alg":"RS256","typ":"JWT"}' | b64url)
          # iat 60 s back for clock drift; exp at most 10 minutes ahead.
          payload=$(jq -cn --argjson now "$now" --arg iss ${github.clientId} \
            '{iat: ($now - 60), exp: ($now + 540), iss: $iss}' | b64url)
          sig=$(printf '%s.%s' "$header" "$payload" \
            | openssl dgst -sha256 -sign "$CREDENTIALS_DIRECTORY/app-key" | b64url)
          jwt="$header.$payload.$sig"

          mint() {
            local dir=$1 permissions=$2 token
            token=$(curl -fsS -X POST \
              -H "Authorization: Bearer $jwt" \
              -H "Accept: application/vnd.github+json" \
              -H "X-GitHub-Api-Version: 2022-11-28" \
              --data "$permissions" \
              https://api.github.com/app/installations/${github.installationId}/access_tokens \
              | jq -er .token)
            mkdir -p "$dir"
            printf '%s' "$token" >"$dir/.github-token.tmp"
            chmod 0444 "$dir/.github-token.tmp"
            mv -f "$dir/.github-token.tmp" "$dir/github-token"
          }
          ${lib.concatStrings (
            lib.mapAttrsToList (name: vm: ''
              mint ${shareDir name} ${
                lib.escapeShellArg (builtins.toJSON { permissions = vm.githubPermissions; })
              }
            '') vms
          )}
        '';
      };

      # mangle PREROUTING runs before routing, so one chain covers traffic to
      # the LAN, to the tailnet through daddy's tailscale0 (tailscaled's own
      # ts-forward chain would accept it) and to daddy's own addresses.
      # mangle cannot REJECT, so blocked connections time out.
      # The FORWARD rule keeps the VMs unreachable from the LAN: with
      # forwarding on, a LAN host routing 10.77.0.0/24 via daddy would get in.
      egress = pkgs.writeShellApplication {
        name = "agent-box-egress";
        runtimeInputs = [ config.networking.firewall.package ];
        text = ''
          chain=agent-box-egress
          down() {
            while iptables -w -t mangle -D PREROUTING -i vm-+ -j "$chain" 2>/dev/null; do :; done
            iptables -w -t mangle -F "$chain" 2>/dev/null || true
            iptables -w -t mangle -X "$chain" 2>/dev/null || true
            while ip6tables -w -t mangle -D PREROUTING -i vm-+ -j DROP 2>/dev/null; do :; done
            while iptables -w -t mangle -D FORWARD -o vm-+ -m conntrack ! --ctstate ESTABLISHED,RELATED -j DROP 2>/dev/null; do :; done
          }
          up() {
            down
            iptables -w -t mangle -N "$chain"
            iptables -w -t mangle -A "$chain" -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
            # INVALID packets skip NAT and would leave with a 10.77 source.
            iptables -w -t mangle -A "$chain" -m conntrack --ctstate INVALID -j DROP
            # Each VM only with its own address, so logs name the right VM.
            ${lib.concatStrings (
              lib.mapAttrsToList (_: vm: ''
                iptables -w -t mangle -A "$chain" -i ${vm.id} ! -s ${vm.address}/32 -j DROP
              '') vms
            )}
            # dnsmasq logs every query, so DNS stays out of the rate-limited log.
            for proto in udp tcp; do
              iptables -w -t mangle -A "$chain" -p "$proto" -d ${hostAddress} --dport 53 -j RETURN
            done
            # Egress audit trail: every other new connection, allowed or not.
            iptables -w -t mangle -A "$chain" -m conntrack --ctstate NEW \
              -m limit --limit 60/min --limit-burst 200 -j LOG --log-prefix "agent-box: "
            # Network debugging on the LAN.
            iptables -w -t mangle -A "$chain" -p icmp -d 192.168.0.0/16 -j RETURN
            iptables -w -t mangle -A "$chain" -p tcp -d ${k3sApi} --dport 6443 -j RETURN
            iptables -w -t mangle -A "$chain" -p tcp -d ${hostAddress} --dport ${toString grafanaProxyPort} -j RETURN
            for net in 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 \
              192.168.0.0/16 224.0.0.0/4 240.0.0.0/4; do
              iptables -w -t mangle -A "$chain" -d "$net" -j DROP
            done
            # VMs get no IPv6.
            ip6tables -w -t mangle -I PREROUTING -i vm-+ -j DROP
            iptables -w -t mangle -I FORWARD -o vm-+ -m conntrack ! --ctstate ESTABLISHED,RELATED -j DROP
            # Jump last, so traffic never meets a half-built chain.
            iptables -w -t mangle -I PREROUTING -i vm-+ -j "$chain"
          }
          "$1"
        '';
      };
    in
    {
      imports = [
        inputs.microvm.nixosModules.host
        # The VMs run from daddy's store, so daddy fetches their agent packages.
        inputs.self.modules.nixos.llm-agents-cache
      ];

      microvm.vms = lib.mapAttrs (name: vm: {
        specialArgs = {
          inherit inputs;
          vm = vm // {
            inherit name hostAddress grafanaProxyPort;
            shareDir = shareDir name;
          };
        };
        config = ./_agent-box-guest.nix;
      }) vms;

      systemd.network.networks = lib.mapAttrs' (
        _: vm:
        lib.nameValuePair "30-${vm.id}" {
          matchConfig.Name = vm.id;
          address = [ "${hostAddress}/32" ];
          routes = [ { Destination = "${vm.address}/32"; } ];
          # The tap gets carrier only once its VM runs, and the VM starts after
          # network-online.target, so waiting on it times out every boot.
          linkConfig.RequiredForOnline = "no";
        }
      ) vms;

      networking.nat = {
        enable = true;
        internalIPs = [ subnet ];
        externalInterface = lanUplink;
      };
      networking.firewall.interfaces = lib.mapAttrs' (
        _: vm:
        lib.nameValuePair vm.id {
          allowedUDPPorts = [ 53 ];
          allowedTCPPorts = [
            53
            grafanaProxyPort
          ];
        }
      ) vms;

      # Grafana for `grafana-sandbox` in the VMs. Its address is the k3s ingress,
      # which serves every LAN app by Host header, so the egress chain cannot
      # open it for Grafana alone. The token stays here; Grafana limits it to
      # the "Agent sandbox" folder, and the paths leave out the rest of the API.
      # No `bind`: the VMs' taps, which hold hostAddress, may come up after
      # caddy. The firewall opens the port on the taps only.
      services.caddy = {
        enable = true;
        environmentFile = config.sops.templates.agent-box-grafana-env.path;
        virtualHosts."http://:${toString grafanaProxyPort}".extraConfig = ''
          @drafts path /api/dashboards/db /api/dashboards/uid/sandbox-* /apis/dashboard.grafana.app/*/namespaces/default/dashboards/sandbox-* /render/d/sandbox-*
          handle @drafts {
            reverse_proxy https://grafana.lan.zebradil.dev {
              header_up Host {upstream_hostport}
              header_up Authorization "Bearer {env.GRAFANA_SANDBOX_TOKEN}"
              header_up -Cookie
            }
          }
          handle {
            respond "not available from the agent box" 403
          }
        '';
      };
      sops.secrets.agent-box-grafana-token = {
        sopsFile = ../../../secrets/homelab-grafana.yaml;
        key = "token";
      };
      sops.templates.agent-box-grafana-env = {
        content = "GRAFANA_SANDBOX_TOKEN=${config.sops.placeholder.agent-box-grafana-token}";
        restartUnits = [ "caddy.service" ];
      };

      # The VMs' resolver, so every query lands in the journal per client
      # address (journalctl -u dnsmasq).
      services.dnsmasq = {
        enable = true;
        # daddy itself keeps resolving through the router.
        resolveLocalQueries = false;
        settings = {
          listen-address = hostAddress;
          # Taps appear only while their VM runs.
          bind-dynamic = true;
          no-resolv = true;
          no-hosts = true;
          server = [ "192.168.0.1" ];
          log-queries = true;
        };
      };

      sops.secrets.agent-box-github-app-key.sopsFile = ../../../secrets/hosts/daddy.yaml;

      # Tokens are 0444 so agent in the VM can read them; the 0700 parent keeps
      # them from daddy's other users. virtiofsd runs as root and exports only
      # the per-VM directory.
      systemd.tmpfiles.rules = [
        "d /run/agent-box 0700 root root -"
      ]
      ++ lib.mapAttrsToList (name: _: "d ${shareDir name} 0755 root root -") vms;

      systemd.timers.agent-box-github-token = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnActiveSec = "0";
          OnUnitActiveSec = "30min";
        };
      };

      # Fail closed: a VM starts only once the egress chain is in place, and
      # stops when the chain goes away.
      systemd.services = {
        agent-box-github-token = {
          description = "Mint GitHub App installation tokens for agent-box VMs";
          after = [ "network-online.target" ];
          wants = [ "network-online.target" ];
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${githubToken}/bin/agent-box-github-token";
            LoadCredential = [ "app-key:${config.sops.secrets.agent-box-github-app-key.path}" ];
            ReadWritePaths = [ "/run/agent-box" ];
            ProtectSystem = "strict";
            ProtectHome = true;
            PrivateTmp = true;
            NoNewPrivileges = true;
          };
        };

        agent-box-egress = {
          description = "Egress filter for agent-box VMs";
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${egress}/bin/agent-box-egress up";
            ExecStop = "${egress}/bin/agent-box-egress down";
          };
        };
      }
      // lib.mapAttrs' (
        name: _:
        lib.nameValuePair "microvm@${name}" {
          requires = [ "agent-box-egress.service" ];
          # A failed first mint must not keep the VM down; the timer retries.
          wants = [ "agent-box-github-token.service" ];
          after = [
            "agent-box-egress.service"
            "agent-box-github-token.service"
          ];
          # The overlay's Nix database does not survive a reboot (see
          # _agent-box-guest.nix); microvm.nix recreates the image empty.
          serviceConfig.ExecStartPre = [
            "${pkgs.coreutils}/bin/rm -f ${config.microvm.stateDir}/${name}/nix-store-overlay.img"
          ];
        }
      ) vms;
    };
}
