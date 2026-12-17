_: {
  # Headless dual-link networking: wired (USB NIC) primary, WiFi hot standby.
  # Both links stay up; the kernel prefers wired via route metric and falls to
  # WiFi automatically when the wired carrier drops. No health-check daemon —
  # a dead route simply disappears and the next-lowest metric takes over.
  flake.modules.nixos.dual-net =
    {
      config,
      lib,
      ...
    }:
    let
      cfg = config.znix.dualNet;
    in
    {
      options.znix.dualNet = {
        enable = lib.mkEnableOption "headless dual-link networking (networkd + iwd, wired primary, WiFi fallback)";
        address = lib.mkOption {
          type = lib.types.str;
          example = "192.168.0.110/16";
          description = ''
            Static IPv4 CIDR for the wired (primary) link. This is the host's
            canonical/reachable address. The prefix length must match the
            router's LAN prefix — a narrower one makes DHCP clients outside it
            off-subnet, and their return traffic hairpins through the router.
          '';
        };
        fallbackAddress = lib.mkOption {
          type = lib.types.str;
          example = "192.168.0.120/16";
          description = "Static IPv4 CIDR for the WiFi fallback link. Unpublished; carries a higher-metric default route for recovery when wired is down.";
        };
        gateway = lib.mkOption {
          type = lib.types.str;
          default = "192.168.0.1";
          description = "Default gateway / router. Also used as the DNS server.";
        };
      };

      config = lib.mkIf cfg.enable {
        networking = {
          # Search `lan` rather than any fallback domain so unresolved local
          # subdomains don't leak upstream (#237).
          search = [ "lan" ];
          useDHCP = false;
          wireless.iwd = {
            enable = true;
            # Keep the driver's interface instead of one iwd creates as its
            # netlink socket owner. The kernel destroys an owned interface when
            # any generic-netlink socket with the owner's port ID closes, in any
            # network namespace (nl80211_netlink_notify skips the netns check).
            # Container processes reuse iwd's boot-time PID as their port ID:
            # piraeus ha-controller's drbdsetup did, and WiFi vanished ~32 min
            # after every boot.
            settings.DriverQuirks.DefaultInterface = "*";
          };
          nameservers = [ cfg.gateway ];
        };

        services.resolved.enable = false;

        # Both links sit on the same subnet, and Linux answers ARP for any local
        # address on any link by default. A LAN client then caches whichever
        # reply won the race, often the WiFi MAC, and sends to this host over
        # WiFi while replies leave wired. arp_filter answers only on the link the
        # kernel would route the reply through: wired while it is up, WiFi
        # after failover.
        boot.kernel.sysctl."net.ipv4.conf.all.arp_filter" = 1;

        systemd.network = {
          enable = true;

          # "Online" means reachable by *some* link. Without this, wait-online
          # blocks until every managed link is up, so a single dead cable would
          # hang boot on a box whose whole point is surviving one dead link.
          wait-online.anyInterface = true;

          networks = {
            # Wired USB NIC. Path=*usb* pins it to hardware on the USB bus,
            # excluding k3s's flannel/cni/veth interfaces (also Type=ether but
            # with no Path). Lower metric => preferred over WiFi.
            "20-wired" = {
              matchConfig = {
                Type = "ether";
                Path = "*usb*";
              };
              # RouteMetric sets the on-link subnet route's metric. Every k3s
              # node is on this /16, so all node-to-node traffic (flannel VXLAN,
              # ClusterIP backends) is on-link and never touches the default
              # route below — without this the wired and WiFi subnet routes are
              # equal-cost and the kernel sends the overlay out WiFi at random.
              addresses = [
                {
                  Address = cfg.address;
                  RouteMetric = 100;
                }
              ];
              routes = [
                {
                  Gateway = cfg.gateway;
                  Metric = 100;
                }
              ];
            };

            # WiFi hot standby. Higher metric => used only when wired is down,
            # for both the default route and the on-link subnet route.
            "10-wlan" = {
              matchConfig.Type = "wlan";
              addresses = [
                {
                  Address = cfg.fallbackAddress;
                  RouteMetric = 600;
                }
              ];
              routes = [
                {
                  Gateway = cfg.gateway;
                  Metric = 600;
                }
              ];
            };
          };
        };

        # iwd stores the derived PreSharedKey next to the file; make sure the
        # dir exists before iwd starts (sops renders the file into it).
        systemd.tmpfiles.rules = [ "d /var/lib/iwd 0700 root root -" ];

        sops.secrets.dust-psk.sopsFile = ../../secrets/hosts/k3s.yaml;
        sops.templates."iwd-dust" = {
          # iwd's known-network file. Presence => autoconnect on boot.
          path = "/var/lib/iwd/DUST.psk";
          mode = "0600";
          restartUnits = [ "iwd.service" ];
          content = ''
            [Security]
            Passphrase=${config.sops.placeholder.dust-psk}
          '';
        };
      };
    };
}
