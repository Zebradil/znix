{
  config,
  lib,
  withSystem,
  ...
}:
let
  k3sNodes = (import ./_k3s-nodes.nix { inherit config lib; }).nodes;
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
        # Set on a node whose cordon the rollout added, so lifting it after the
        # reboot, or after a refused one, leaves an operator's cordon in place.
        cordonMark = "znix.zebradil.dev/rollout-cordon";
        # `run` prefixes each kubectl call, such as a deadline wrapper. The
        # uncordon comes first: a stray mark on a schedulable node is replaced
        # by the next drain, a cordon without its mark would stay.
        uncordonIfOurs = run: ''
          uncordon_if_ours() {
            local ours
            ours=$(${run} ${kubectl} get node "$SCRY_HOST" -o jsonpath='{.metadata.annotations.${
              lib.replaceStrings [ "." ] [ "\\." ] cordonMark
            }}') || return
            [[ $ours == true ]] || return 0
            ${run} ${kubectl} uncordon "$SCRY_HOST" || return
            ${run} ${kubectl} annotate node "$SCRY_HOST" ${cordonMark}-
          }
        '';
        # A switch restarts k3s without stopping pods; only a reboot is drained.
        drain = pkgs.writeShellApplication {
          name = "k3s-drain";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.kubectl
          ];
          text = ''
            [[ $SCRY_REBOOT == 1 ]] || exit 0
            # A new host joins the cluster only when this rollout starts its k3s.
            # A failed lookup is not an answer and still fails the hook.
            registered=$(${kubectl} get node "$SCRY_HOST" --ignore-not-found -o name)
            if [[ -z $registered ]]; then
              echo "$SCRY_HOST has not joined the cluster yet, nothing to drain"
              exit 0
            fi
            # A node already cordoned keeps its mark as it is: present after a
            # failed run of the rollout, which a retry still lifts, absent for an
            # operator's cordon.
            # shortcut: a mark left by a failed run, on a node an operator then
            # uncordoned and cordoned again by hand, reads as the rollout's;
            # remove the mark with the manual uncordon.
            unschedulable=$(${kubectl} get node "$SCRY_HOST" -o jsonpath='{.spec.unschedulable}')
            if [[ $unschedulable != true ]]; then
              ${kubectl} annotate --overwrite node "$SCRY_HOST" ${cordonMark}=true
            fi
            # brigada's CI job pods have no controller, so drain refuses a node
            # that runs one, and --force would kill the job. The cordon keeps new
            # jobs away while the running ones finish. This wait plus the drain's
            # 15 minutes stay below scry's 30-minute hook timeout.
            ${kubectl} cordon "$SCRY_HOST"
            deadline=$((SECONDS + 840))
            while :; do
              jobs=$(${kubectl} get pods -A -l brigada.zebradil.dev/kind=job \
                --field-selector "spec.nodeName=$SCRY_HOST,status.phase!=Succeeded,status.phase!=Failed" -o name)
              [[ -n $jobs ]] || break
              if ((SECONDS >= deadline)); then
                printf 'CI jobs still running on %s after 14m, not draining:\n%s\n' "$SCRY_HOST" "$jobs" >&2
                exit 1
              fi
              printf 'waiting for CI jobs:\n%s\n' "$jobs"
              sleep 15
            done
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
        # as out of sync. The whole hook, kubectl calls and cleanup included,
        # ends within 25 minutes, below scry's 30-minute hook timeout, so the
        # hook can say why it failed.
        # It runs twice: before the drain, and as a preReboot hook after the
        # drain (up to 15 minutes) and the boot activation (up to 10), since a
        # surviving replica can fail meanwhile. The second run lifts the
        # rollout's cordon when it fails, so a refused reboot leaves no node
        # cordoned that was not cordoned before; it keeps a minute of its
        # budget for that.
        mkDrbdSynced =
          name: restoreCordon:
          pkgs.writeShellApplication {
            inherit name;
            runtimeInputs = [
              pkgs.coreutils
              pkgs.kubectl
              pkgs.jq
            ];
            text = ''
              [[ $SCRY_REBOOT == 1 ]] || exit 0
              end=$((SECONDS + 1500))
              # SIGKILL for a call that ignores SIGTERM, this many seconds later.
              grace=5
              deadline=$((end - ${if restoreCordon then "60" else "0"}))
              bounded() {
                local left=$((deadline - grace - SECONDS))
                ((left > 0)) || return 124
                timeout -k "$grace" "$left" "$@"
              }
              ${lib.optionalString restoreCordon ''
                # shellcheck disable=SC2329 # invoked by the EXIT trap
                ${uncordonIfOurs "bounded"}
                # shellcheck disable=SC2329 # invoked by the EXIT trap
                restore_cordon_on_failure() {
                  local rc=$?
                  if ((rc != 0)); then
                    deadline=$end
                    uncordon_if_ours || echo "could not lift the rollout's cordon on $SCRY_HOST" >&2
                  fi
                  exit "$rc"
                }
                trap restore_cordon_on_failure EXIT
              ''}
              ns=piraeus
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
                  bounded jq -c '[.items[] | select(.spec.csi.driver == "linstor.csi.linbit.com") | .spec.csi.volumeHandle]'); then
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
                  if ! bounded jq -se 'length == 1 and (.[0] | type == "array")' <<<"$status" >/dev/null 2>&1; then
                    problems+="$node: drbdsetup status is not one JSON array"$'\n'
                    continue
                  fi
                  # shellcheck disable=SC2016 # a jq program, behind the wrapper
                  if ! report=$(bounded jq -c --arg node "$node" '{node: $node, status: .}' <<<"$status"); then
                    problems+="$node: cannot read drbdsetup status"$'\n'
                    continue
                  fi
                  statuses+=$report$'\n'
                done
                # Parsing counts against the deadline too: a verdict that
                # arrives after it is not taken.
                # shellcheck disable=SC2016 # a jq program, behind the wrapper
                if ! verdict=$(bounded jq -rs --argjson volumes "$volumes" '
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
                ' <<<"$statuses"); then
                  verdict="cannot evaluate the satellite statuses"
                fi
                problems+=$verdict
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
            ${uncordonIfOurs ""}
            if [[ $SCRY_REBOOT == 1 ]]; then
              uncordon_if_ours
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
            ];
            preReboot = [ (lib.getExe (mkDrbdSynced "drbd-synced-before-reboot" true)) ];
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
