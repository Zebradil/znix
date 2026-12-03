{ inputs, ... }:
{
  flake-file.inputs.microvm = {
    url = "github:microvm-nix/microvm.nix";
    inputs.nixpkgs.follows = "nixpkgs";
  };

  # Agent box: microVMs that run AI coding agents unattended, one VM per
  # permission profile. Root inside a VM is not root here; the VM reaches the
  # internet but not the LAN, the tailnet or daddy itself (DNS aside).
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
        };
      };
      lanUplink = "enp6s0";
      k3sApi = "192.168.0.100";

      # mangle PREROUTING runs before routing, so one chain covers traffic to
      # the LAN, to the tailnet through daddy's tailscale0 (tailscaled's own
      # ts-forward chain would accept it) and to daddy's own addresses.
      # mangle cannot REJECT, so blocked connections time out.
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
          }
          up() {
            down
            iptables -w -t mangle -N "$chain"
            iptables -w -t mangle -A "$chain" -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
            iptables -w -t mangle -A "$chain" ! -s ${subnet} -j DROP
            # Egress audit trail: every new connection, allowed or not.
            iptables -w -t mangle -A "$chain" -m conntrack --ctstate NEW \
              -m limit --limit 60/min --limit-burst 200 -j LOG --log-prefix "agent-box: "
            for proto in udp tcp; do
              iptables -w -t mangle -A "$chain" -p "$proto" -d ${hostAddress} --dport 53 -j RETURN
            done
            # Network debugging on the LAN.
            iptables -w -t mangle -A "$chain" -p icmp -d 192.168.0.0/16 -j RETURN
            iptables -w -t mangle -A "$chain" -p tcp -d ${k3sApi} --dport 6443 -j RETURN
            for net in 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 \
              192.168.0.0/16 224.0.0.0/4 240.0.0.0/4; do
              iptables -w -t mangle -A "$chain" -d "$net" -j DROP
            done
            # VMs get no IPv6.
            ip6tables -w -t mangle -I PREROUTING -i vm-+ -j DROP
            # Jump last, so traffic never meets a half-built chain.
            iptables -w -t mangle -I PREROUTING -i vm-+ -j "$chain"
          }
          "$1"
        '';
      };
    in
    {
      imports = [ inputs.microvm.nixosModules.host ];

      microvm.vms = lib.mapAttrs (name: vm: {
        specialArgs = {
          inherit inputs;
          vm = vm // {
            inherit name hostAddress;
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
          allowedTCPPorts = [ 53 ];
        }
      ) vms;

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

      # Fail closed: a VM starts only once the egress chain is in place, and
      # stops when the chain goes away.
      systemd.services = {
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
          after = [ "agent-box-egress.service" ];
          # The overlay's Nix database does not survive a reboot (see
          # _agent-box-guest.nix); microvm.nix recreates the image empty.
          serviceConfig.ExecStartPre = [
            "${pkgs.coreutils}/bin/rm -f ${config.microvm.stateDir}/${name}/nix-store-overlay.img"
          ];
        }
      ) vms;
    };
}
