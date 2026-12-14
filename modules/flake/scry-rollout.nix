{
  config,
  lib,
  withSystem,
  ...
}:
let
  # Server first: an agent must never run a newer k3s than the server. d1 last:
  # it is the LAN resolver, and a failed host stops the group, so a bad
  # generation shows on d3 and d2 before it can take DNS down
  # (docs/adr/0009-scry-apply-rollouts.md).
  k3sNodes = [
    "junior"
    "d3"
    "d2"
    "d1"
  ];
in
{
  # Rollout policy for `scry --apply` (scry spec 15.5): what `colmena apply`
  # plus `nix run .#k3s-roll` do by hand per docs/adr/0008-k3s-rolling-reboots.md.
  # Hooks run on the deployer; they pin the cluster's kubectl context, since the
  # ambient one may point at any other cluster in the kubeconfig, and reach the
  # API server by address, so a broken LAN resolver on d1 cannot leave a node
  # cordoned.
  flake.scryRollout = lib.genAttrs config.systems (
    system:
    withSystem system (
      { pkgs, ... }:
      let
        kubectl = "kubectl --context homelab-lan --server https://${config.flake.lib.sshHosts.junior.lan}:6443 --tls-server-name k8s.junior.lan.zebradil.dev";
        # A switch restarts k3s without stopping pods; only a reboot is drained.
        drain = pkgs.writeShellApplication {
          name = "k3s-drain";
          runtimeInputs = [ pkgs.kubectl ];
          text = ''
            [[ $SCRY_REBOOT == 1 ]] || exit 0
            ${kubectl} drain "$SCRY_HOST" --ignore-daemonsets --delete-emptydir-data --timeout=15m
          '';
        };
        # Piraeus keeps two replicas per volume, so a node may go down only
        # while every other node holds an up-to-date copy. Each satellite
        # reports its local disks and its connections; a node that is down
        # shows as a missing connection on its peers. A failed exec or query
        # fails the hook rather than reading as in sync. Passes when Piraeus is
        # not installed.
        drbdSynced = pkgs.writeShellApplication {
          name = "drbd-synced";
          runtimeInputs = [
            pkgs.kubectl
            pkgs.jq
          ];
          text = ''
            [[ $SCRY_REBOOT == 1 ]] || exit 0
            ns=piraeus
            # Below scry's 30-minute hook timeout, so the hook can say why.
            deadline=$((SECONDS + 1500))
            while :; do
              pods=$(${kubectl} -n "$ns" get pods -l app.kubernetes.io/component=linstor-satellite -o name)
              [[ -n $pods ]] || exit 0
              unsynced=""
              for pod in $pods; do
                out=$(${kubectl} -n "$ns" exec "$pod" -c linstor-satellite -- drbdsetup status --json | jq -r --arg pod "''${pod#pod/}" '
                  .[] | .name as $r
                  | (.devices[] | select(."disk-state" != "UpToDate" and ."disk-state" != "Diskless")
                      | "\($pod) \($r): disk \(."disk-state")"),
                    (.connections[] | select(."connection-state" != "Connected")
                      | "\($pod) \($r): peer \(.name) \(."connection-state")")
                ')
                [[ -z $out ]] || unsynced+="$out"$'\n'
              done
              [[ -n $unsynced ]] || exit 0
              if ((SECONDS > deadline)); then
                printf 'DRBD not in sync, not rebooting %s:\n%s' "$SCRY_HOST" "$unsynced" >&2
                exit 1
              fi
              printf 'waiting for DRBD sync:\n%s' "$unsynced"
              sleep 30
            done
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
              until [[ $(${kubectl} get node "$SCRY_HOST" -o jsonpath='{.status.nodeInfo.bootID}' 2>/dev/null || true) == "$boot_id" ]]; do
                if ((SECONDS > deadline)); then
                  echo "$SCRY_HOST: kubelet did not report boot $boot_id within 10m; left cordoned" >&2
                  exit 1
                fi
                sleep 5
              done
            fi
            # Agents start only once the server is Ready (ADR 0008, #249).
            ${kubectl} wait --for=condition=Ready "node/$SCRY_HOST" --timeout=10m
            if [[ $SCRY_REBOOT == 1 ]]; then
              ${kubectl} uncordon "$SCRY_HOST"
            fi
          '';
        };
        # Waits until AdGuard answers a name its split-horizon rule rewrites to
        # a CNAME of lan.zebradil.dev; the public zone answers it with
        # Cloudflare's addresses instead, so an upstream answer cannot pass.
        dnsAnswers = pkgs.writeShellApplication {
          name = "dns-answers";
          runtimeInputs = [ pkgs.dig ];
          text = ''
            resolver=192.168.0.53 # znix.adguard.serviceAddress
            probe() {
              [[ $(dig +short +time=2 +tries=1 "@$resolver" dns-probe.zebradil.dev A | head -n1) == lan.zebradil.dev. ]]
            }
            deadline=$((SECONDS + 300))
            until probe; do
              # The next attempt takes up to 7 s: the sleep and dig's timeout.
              if ((SECONDS + 7 > deadline)); then
                echo "$resolver did not rewrite dns-probe.zebradil.dev within 5m" >&2
                exit 1
              fi
              sleep 5
            done
          '';
        };
        # Nix builds and image builds in progress on daddy: build users with a
        # process, and BuildKit client connections (buildx holds one per build).
        # Runs through bash, since the target user's login shell may be fish.
        # `ps -G` exits 1 both when nothing matches and on errors, so list every
        # process and filter: a failed probe then fails the hook instead of
        # reading as idle.
        builderLoad = ''
          set -euo pipefail
          builds=$(ps -e -o rgroup=,uid= | awk '$1 == "nixbld" { u[$2] } END { print length(u) }')
          images=$(ss -Htn state established '( sport = :1234 )' | wc -l)
        '';
        # scry runs no check hooks for a host whose reboot is pending (spec 15.3
        # case 4), so its summary shows no builder load; the pre hook still waits.
        builderBusy = pkgs.writeShellApplication {
          name = "builder-busy";
          runtimeInputs = [ pkgs.openssh ];
          text = ''
            ssh "$SCRY_TARGET" bash -s <<'EOF'
            ${builderLoad}
            echo "$builds builds, $images image builds running"
            EOF
          '';
        };
        # nix-daemon keeps its builds across a restart (KillMode=process); a
        # reboot or a BuildKit restart kills them. No gate stops new builds, so
        # one starting between this check and the activation is lost. scry's
        # hook timeout (30m) bounds the wait.
        builderWaitIdle = pkgs.writeShellApplication {
          name = "builder-wait-idle";
          runtimeInputs = [ pkgs.openssh ];
          text = ''
            [[ $SCRY_REBOOT == 1 || " $SCRY_UNITS_RESTART $SCRY_UNITS_STOP " == *" buildkit.service "* ]] || exit 0
            ssh "$SCRY_TARGET" bash -s <<'EOF'
            while :; do
              ${builderLoad}
              ((builds + images == 0)) && exit 0
              echo "waiting: $builds builds, $images image builds running"
              sleep 30
            done
            EOF
          '';
        };
      in
      {
        groups.k3s = {
          members = k3sNodes;
          criticalUnits = [ "k3s.service" ];
          hooks = {
            pre = [
              (lib.getExe drbdSynced)
              (lib.getExe drain)
            ];
            # DNS after every node, once it is Ready and uncordoned: a failed
            # probe fails the host without leaving it cordoned.
            post = [
              (lib.getExe ready)
              (lib.getExe dnsAnswers)
            ];
          };
        };
        # The LAN resolver (docs/adr/0006-lan-dns-service-address.md).
        hosts.d1.criticalUnits = [ "adguardhome.service" ];
        # Remote builder for every host and for CI.
        hosts.daddy = {
          criticalUnits = [
            "buildkit.service"
            "jellyfin.service"
            "kasha.service"
          ];
          hooks = {
            check = [ (lib.getExe builderBusy) ];
            pre = [ (lib.getExe builderWaitIdle) ];
          };
        };
      }
    )
  );
}
