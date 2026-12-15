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
        # Piraeus keeps every volume on two diskful nodes (storage class
        # piraeus-r2-v1), plus a diskless tiebreaker on a third node for
        # quorum. A node may go down only while every volume has UpToDate
        # replicas on two distinct nodes, so the copy that stays up is current.
        # A disk that failed turns Diskless while its connections stay
        # Connected, so the check counts UpToDate replicas instead of trusting
        # connection states. The volumes to count come from the PVs the LINSTOR
        # CSI driver provisioned (volume handle = LINSTOR resource name), so a
        # volume no satellite reports counts as zero replicas.
        # Once Piraeus is installed (its CRD exists), every satellite must
        # answer with exactly one status document, and any failed call counts
        # as out of sync. The whole check, kubectl calls included, ends within
        # 25 minutes, below scry's 30-minute hook timeout, so the hook can say
        # why it failed.
        # It runs twice: before the drain, and again right before the reboot,
        # since a surviving replica can fail during the drain (up to 15
        # minutes). The second run uncordons the node when it fails, so a
        # refused reboot leaves no cordoned node behind.
        mkDrbdSynced =
          name: uncordonOnFailure:
          pkgs.writeShellApplication {
            inherit name;
            runtimeInputs = [
              pkgs.coreutils
              pkgs.kubectl
              pkgs.jq
            ];
            text = ''
              [[ $SCRY_REBOOT == 1 ]] || exit 0
              ${lib.optionalString uncordonOnFailure ''
                # shellcheck disable=SC2329 # invoked by the EXIT trap
                uncordon_on_failure() {
                  local rc=$?
                  if ((rc != 0)); then
                    timeout 60 ${kubectl} uncordon "$SCRY_HOST" || echo "could not uncordon $SCRY_HOST" >&2
                  fi
                  exit "$rc"
                }
                trap uncordon_on_failure EXIT
              ''}
              ns=piraeus
              deadline=$((SECONDS + 1500))
              bounded() {
                local left=$((deadline - SECONDS))
                ((left > 0)) || return 124
                timeout "$left" "$@"
              }
              # A failed API call fails the hook here instead of reading as
              # "not installed".
              if ! crds=$(bounded ${kubectl} get crd -o name); then
                echo "cannot list CRDs to tell whether Piraeus is installed; not rebooting $SCRY_HOST" >&2
                exit 1
              fi
              [[ $crds == *customresourcedefinition.apiextensions.k8s.io/linstorsatellites.piraeus.io* ]] || exit 0
              unsynced="no satellite status read"$'\n'
              while ((SECONDS < deadline)); do
                problems=""
                statuses=""
                volumes='[]'
                # One LinstorSatellite per node the operator manages.
                if ! nodes=$(bounded ${kubectl} get linstorsatellites.piraeus.io -o jsonpath='{.items[*].metadata.name}'); then
                  problems+="cannot list LinstorSatellites"$'\n'
                elif [[ -z $nodes ]]; then
                  problems+="no LinstorSatellite objects"$'\n'
                fi
                if ! volumes=$(bounded ${kubectl} get pv -o json |
                  jq -c '[.items[] | select(.spec.csi.driver == "linstor.csi.linbit.com") | .spec.csi.volumeHandle]'); then
                  problems+="cannot list LINSTOR volumes"$'\n'
                  volumes='[]'
                fi
                for node in $nodes; do
                  if ! pods=$(bounded ${kubectl} -n "$ns" get pods -l app.kubernetes.io/component=linstor-satellite \
                    --field-selector "spec.nodeName=$node,status.phase=Running" -o name); then
                    problems+="$node: cannot list satellite pods"$'\n'
                    continue
                  fi
                  if [[ -z $pods || $pods == *$'\n'* ]]; then
                    problems+="$node: expected one running satellite, found: ''${pods:-none}"$'\n'
                    continue
                  fi
                  # Output counts only from a probe that succeeded: a failed or
                  # timed-out exec may still have printed a valid document.
                  if ! status=$(bounded ${kubectl} -n "$ns" exec "$pods" -c linstor-satellite -- drbdsetup status --json); then
                    problems+="$node: drbdsetup status failed"$'\n'
                    continue
                  fi
                  if ! jq -se 'length == 1 and (.[0] | type == "array")' <<<"$status" >/dev/null 2>&1; then
                    problems+="$node: drbdsetup status is not one JSON array"$'\n'
                    continue
                  fi
                  statuses+=$(jq -c --arg node "$node" '{node: $node, status: .}' <<<"$status")$'\n'
                done
                problems+=$(jq -rs --argjson volumes "$volumes" '
                  . as $reports
                  | ($volumes[] as $v
                     | [$reports[] | select(any(.status[]; .name == $v
                         and (.devices | length > 0) and all(.devices[]; ."disk-state" == "UpToDate"))) | .node]
                     | unique | length
                     | select(. < 2)
                     | "\($v): UpToDate on \(.) node(s)"),
                    ($reports[] | .node as $n | .status[] | .name as $r | .connections[]
                     | select(."connection-state" != "Connected")
                     | "\($n) \($r): peer \(.name) \(."connection-state")")
                ' <<<"$statuses")
                [[ -n $problems ]] || exit 0
                unsynced=$problems
                printf 'waiting for DRBD sync:\n%s\n' "$unsynced"
                left=$((deadline - SECONDS))
                ((left > 0)) && sleep $((left < 30 ? left : 30))
              done
              printf 'DRBD not confirmed in sync within 25m, not rebooting %s:\n%s\n' "$SCRY_HOST" "$unsynced" >&2
              exit 1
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
              (lib.getExe (mkDrbdSynced "drbd-synced" false))
              (lib.getExe drain)
              (lib.getExe (mkDrbdSynced "drbd-synced-after-drain" true))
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
