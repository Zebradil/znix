{ inputs, lib, ... }:
let
  system = "x86_64-linux";

  # /16, not /24: the router's LAN is 192.168.0.1/16 and its DHCP pool starts at
  # offset 256, so laptops land on 192.168.1.x. A /24 here makes those clients
  # off-subnet, and every reply hairpins through the router's CPU (~280 Mbit,
  # with retransmits) instead of being switched.
  hosts = {
    d1 = {
      address = "192.168.0.111/16";
      fallback = "192.168.0.121/16";
      vpn = "100.104.120.72";
      adguard = true;
    };
    d2 = {
      address = "192.168.0.112/16";
      fallback = "192.168.0.122/16";
      vpn = "100.90.127.59";
    };
    d3 = {
      address = "192.168.0.113/16";
      fallback = "192.168.0.123/16";
      vpn = "100.122.248.98";
    };
    # `wired = false`: no cable yet, so the node lives on its WiFi address and
    # takes no ordinary workloads. To wire a host: plug the cable in, drain it,
    # remove the flag, deploy, then remove the taint by hand (k3s applies
    # --node-taint only when a node first registers):
    # kubectl taint node <host> znix.zebradil.dev/wifi-only-
    d4 = {
      address = "192.168.0.114/16";
      fallback = "192.168.0.124/16";
      vpn = "100.70.46.17";
      wired = false;
    };
    d5 = {
      address = "192.168.0.115/16";
      fallback = "192.168.0.125/16";
      vpn = "100.76.96.49";
      wired = false;
    };
    d6 = {
      address = "192.168.0.116/16";
      fallback = "192.168.0.126/16";
      vpn = "100.114.82.20";
      wired = false;
    };
  };
in
{
  flake = {
    modules.nixos = lib.mapAttrs (name: h: {
      imports = [ inputs.self.modules.nixos.dell-xps-9380 ];
      networking.hostName = name;
      znix.adguard.enable = h.adguard or false;
      znix.dualNet = {
        inherit (h) address;
        fallbackAddress = h.fallback;
      };
      znix.k3sNode = {
        selfLan = lib.head (lib.splitString "/" (if h.wired or true then h.address else h.fallback));
        selfVpn = h.vpn;
      };
      services.k3s.extraFlags = lib.optional (
        !(h.wired or true)
      ) "--node-taint=znix.zebradil.dev/wifi-only=true:NoSchedule";
    }) hosts;

    nixosConfigurations = lib.mergeAttrsList (
      lib.mapAttrsToList (name: _: inputs.self.lib.mkNixos system name { }) hosts
    );

    nixosSystemMap = lib.genAttrs (builtins.attrNames hosts) (_: system);
  };
}
