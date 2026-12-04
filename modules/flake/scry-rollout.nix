{
  config,
  lib,
  withSystem,
  ...
}:
let
  # Server first: an agent must never run a newer k3s than the server.
  k3sNodes = [
    "junior"
    "d1"
    "d2"
    "d3"
  ];
in
{
  # Rollout policy for `scry --apply` (scry spec 15.5): what `colmena apply`
  # plus `nix run .#k3s-roll` do by hand per docs/adr/0008-k3s-rolling-reboots.md.
  # Hooks run on the deployer; they pin the cluster's kubectl context, since the
  # ambient one may point at any other cluster in the kubeconfig.
  flake.scryRollout = lib.genAttrs config.systems (
    system:
    withSystem system (
      { pkgs, ... }:
      let
        context = "homelab-lan";
        # A switch restarts k3s without stopping pods; only a reboot is drained.
        drain = pkgs.writeShellApplication {
          name = "k3s-drain";
          runtimeInputs = [ pkgs.kubectl ];
          text = ''
            [[ $SCRY_REBOOT == 1 ]] || exit 0
            kubectl --context ${context} drain "$SCRY_HOST" --ignore-daemonsets --delete-emptydir-data --timeout=15m
          '';
        };
        ready = pkgs.writeShellApplication {
          name = "k3s-ready";
          runtimeInputs = [
            pkgs.kubectl
            pkgs.openssh
          ];
          text = ''
            if [[ $SCRY_REBOOT == 1 ]]; then
              # The Ready condition from before the reboot can still be current
              # (on the server, until its controller-manager is back); kubelet
              # reporting the host's new boot ID proves it comes from this boot.
              boot_id=$(ssh "$SCRY_TARGET" cat /proc/sys/kernel/random/boot_id)
              deadline=$((SECONDS + 600))
              until [[ $(kubectl --context ${context} get node "$SCRY_HOST" -o jsonpath='{.status.nodeInfo.bootID}' 2>/dev/null || true) == "$boot_id" ]]; do
                if ((SECONDS > deadline)); then
                  echo "$SCRY_HOST: kubelet did not report boot $boot_id within 10m; left cordoned" >&2
                  exit 1
                fi
                sleep 5
              done
            fi
            # Agents start only once the server is Ready (ADR 0008, #249).
            kubectl --context ${context} wait --for=condition=Ready "node/$SCRY_HOST" --timeout=10m
            if [[ $SCRY_REBOOT == 1 ]]; then
              kubectl --context ${context} uncordon "$SCRY_HOST"
            fi
          '';
        };
      in
      {
        groups.k3s = {
          members = k3sNodes;
          criticalUnits = [ "k3s.service" ];
          hooks = {
            pre = [ (lib.getExe drain) ];
            post = [ (lib.getExe ready) ];
          };
        };
        # The LAN resolver (docs/adr/0006-lan-dns-service-address.md).
        hosts.d1.criticalUnits = [ "adguardhome.service" ];
      }
    )
  );
}
