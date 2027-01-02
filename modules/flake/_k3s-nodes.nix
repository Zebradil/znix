# The homelab k3s cluster's nodes, imported where a module needs them. A
# flake.lib value would be forced by its attrsOf type, which evaluates every
# node's configuration inside the importing one and recurses.
{ config, lib }:
let
  # A node that fails over to Wi-Fi masquerades pod traffic to its fallback address.
  fallback =
    h:
    let
      dualNet = config.flake.nixosConfigurations.${h}.config.znix.dualNet or { };
    in
    lib.optional (dualNet.enable or false) (lib.head (lib.splitString "/" dualNet.fallbackAddress));
in
rec {
  # In rollout order. Server first: an agent must never run a newer k3s than
  # the server. d1 last: it is the LAN resolver, and a failed host stops the
  # group, so a bad generation shows on the other agents before it can take DNS down
  # (docs/adr/0009-scry-apply-rollouts.md).
  nodes = [
    "junior"
    "d6"
    "d5"
    "d4"
    "d3"
    "d2"
    "d1"
  ];
  # Where traffic from the nodes, and pod traffic they masquerade, comes from:
  # each node's LAN address, and its Wi-Fi fallback after a failover. The two are
  # the same for a node without a cable.
  addresses = lib.unique (
    map (h: config.flake.lib.sshHosts.${h}.lan) nodes ++ lib.concatMap fallback nodes
  );
}
