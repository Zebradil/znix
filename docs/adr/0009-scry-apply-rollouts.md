# Fleet rollouts through scry apply

Status: accepted. Supersedes the kured and `k3s-roll` drivers of
[ADR 0008](0008-k3s-rolling-reboots.md).

ADR 0008 split a deploy into two colmena runs and left reboots to `k3s-roll`
(hands-on) or kured (unattended, overnight). `scry colmena --apply` now reviews
the change, shows each host's impact, and activates the chosen hosts in the
order and with the hooks of the `scryRollout` flake output
(`modules/flake/scry-rollout.nix`). kured and scry share no lock, so with both in
place two drivers could take nodes down at once.

## Decision

- **Rollouts go through `scry colmena --apply`.** The `k3s` group activates
  `junior, d6, d5, d4, d3, d2, d1`, one at a time: drain before a reboot, check DRBD again
  in a `preReboot` hook after the boot activation, then wait for the node's new
  boot ID and Ready, then uncordon. Only a cordon the drain added is lifted, so
  an operator's maintenance cordon stays. The hooks reach the API server
  at junior's address, not through DNS, so a broken resolver cannot leave a node
  cordoned.
- **The deployer runs the scry this flake locks.** The `preReboot` hook phase
  came after scry v0.9.1 ([scry#106](https://github.com/Zebradil/scry/pull/106));
  an older scry rejects the policy, reading `preReboot` as an unknown field.
  Before the first apply from a revision that bumps scry, switch the deployer's
  home configuration, which installs that scry (`modules/home/cli-tools.nix`).
- **Server first, d1 last.** An agent must never run a newer k3s than the
  server. d1 is the LAN resolver ([ADR 0006](0006-lan-dns-service-address.md)).
  With one node at a time, outages never overlap, so d1's place does not change
  how long DNS is down. It does change what has been tested before d1: a failed
  host stops the group, so a bad generation shows on the other agents before it can take
  DNS down. After every node, once it is Ready and uncordoned, a post hook waits
  up to 5 minutes until `192.168.0.53` answers `dns-probe.zebradil.dev` with
  AdGuard's split-horizon CNAME `lan.zebradil.dev`. The public zone answers that
  name with Cloudflare's addresses, so an upstream answer does not pass.
- **The drain waits for CI jobs.** brigada's job pods have no controller, so
  `kubectl drain` refuses a node that runs one, and `--force` would kill the job.
  The drain hook cordons the node, then waits up to 14 minutes for its running
  jobs before it drains. When they take longer, the hook fails and leaves the
  node cordoned; the next apply continues from there.
- **daddy waits for idle builds.** A check hook shows the Nix builds and image
  builds in progress in the approval summary. Before a reboot, or a switch that
  restarts BuildKit, a pre hook waits until none are left, bounded by scry's hook
  timeout (30 minutes). A switch that only restarts `nix-daemon` does not wait:
  the upstream unit's `KillMode=process` keeps running builds alive. A probe
  that cannot read the load fails the hook rather than reading as idle.
- **kured is removed** from the cluster
  ([myks-homelab#1265](https://github.com/Zebradil/myks-homelab/pull/1265)).
  On 2026-12-04, after the merge, its DaemonSet and ArgoCD Application were
  gone; the empty `kured` namespace stays. Its prototype stays for a later
  re-enable.

## Considered options

- **A drain gate on daddy**: the builder's forced command refuses new sessions
  while a flag file exists, so no build starts between the idle check and the
  reboot. Rejected for now: it changes the path every host's remote builds use,
  and how clients react to a refused session is unverified. The race it closes
  costs one CI job, which can be re-run.
- **Keep kured with lock hooks** around each scry run. Rejected: kured's logs show
  no reboot so far, and a second reboot driver needs a lock protocol for little
  gain.

## Consequences

- A host left `reboot pending` (switched, not rebooted) stays pending until the
  next apply with the `reboot` action; nothing reboots it overnight.
- The rollout hooks need the deployer on the LAN: kubectl's `homelab-lan`
  context, junior's address and the resolver address.
- scry runs no check hooks for a host whose reboot is already pending (scry
  spec 15.3 case 4), so for daddy in that state the approval summary shows no
  builder load. The pre hook still waits for idle builds before the reboot.
- `k3s-roll` still works by hand but is no longer the documented path.
  `k3s-reboot-required` stays on the nodes for hands-on checks.
