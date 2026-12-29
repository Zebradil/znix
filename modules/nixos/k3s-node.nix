{ config, lib, ... }:
let
  k3sNodeAddresses = (import ../flake/_k3s-nodes.nix { inherit config lib; }).addresses;
in
{
  # Shared plumbing for every k3s node in the homelab cluster (agents + the
  # `junior` server). Both roles are also workers, so they share the same
  # datastore token, Harbor pull credentials, iSCSI host wiring and worker
  # firewall. Role-specific bits (agent `serverAddr`, server flags) live in the
  # consuming module.
  flake.modules.nixos.k3s-node =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.znix.k3sNode;
      iscsiReplacementTimeout = 600;
    in
    {
      options.znix.k3sNode = {
        enable = lib.mkEnableOption "k3s node plumbing shared by agents and the server";

        # No defaults: a k3s node must declare both, else /etc/hosts below errors
        # at eval. Self-referential names every node resolves locally — resolved
        # is off fleet-wide, so MagicDNS/router DNS can't serve these.
        selfLan = lib.mkOption {
          type = lib.types.str;
          example = "192.168.0.100";
          description = "This node's LAN IPv4, published as `node.k8s.lan` in /etc/hosts.";
        };
        selfVpn = lib.mkOption {
          type = lib.types.str;
          example = "100.85.146.64";
          description = "This node's tailscale IPv4, published as `node.k8s.vpn` in /etc/hosts.";
        };
      };

      config = lib.mkIf cfg.enable {
        # Stable self-names for the local node over LAN and tailscale.
        networking.hosts = {
          ${cfg.selfLan} = [ "node.k8s.lan" ];
          ${cfg.selfVpn} = [ "node.k8s.vpn" ];
        };

        sops = {
          secrets = {
            k3s-token.sopsFile = ../../secrets/hosts/k3s.yaml;
            oci-registry-password.sopsFile = ../../secrets/hosts/k3s.yaml;
          };
          templates."registries.yaml" = {
            path = "/etc/rancher/k3s/registries.yaml";
            mode = "0600";
            content = ''
              mirrors:
                oci.zebradil.dev:
                  endpoint:
                    - https://oci.zebradil.dev
              configs:
                oci.zebradil.dev:
                  auth:
                    username: "robot$homelab-puller"
                    password: "${config.sops.placeholder.oci-registry-password}"
            '';
          };
        };

        # CoreDNS ships with `dnsPolicy: Default`, so its upstream is whatever
        # kubelet's resolv-conf held when the pod started — and the forward
        # plugin reads that file exactly once, at start. Pointing kubelet at
        # /etc/resolv.conf therefore makes cluster-wide DNS hostage to a file
        # any runtime daemon may rewrite: tailscale's MagicDNS put
        # 100.100.100.100 there, and once that entry went away CoreDNS kept
        # forwarding to the dead resolver and SERVFAILed every external name
        # until the deployment was restarted by hand. This copy is Nix-owned,
        # so the cluster's upstream can only move on a rebuild.
        #
        # Editing `networking.nameservers` still needs a
        # `kubectl -n kube-system rollout restart deploy/coredns` to take
        # effect — a rebuild rewrites the file, CoreDNS does not re-read it.
        assertions = [
          {
            assertion = config.networking.nameservers != [ ];
            message = "znix.k3sNode: networking.nameservers must be set — it is the cluster's DNS upstream, and an empty resolv-conf stops CoreDNS from starting.";
          }
        ];

        environment.etc."rancher/k3s/resolv.conf".text = lib.concatMapStrings (
          ns: "nameserver ${ns}\n"
        ) config.networking.nameservers;

        services.k3s = {
          enable = true;
          package = pkgs.k3s_1_36;
          tokenFile = config.sops.secrets.k3s-token.path;
          extraFlags = [
            "--kubelet-arg=resolv-conf=/etc/rancher/k3s/resolv.conf"
            # Without it the node IP is autodetected on every status sync. A
            # dual-net host has a wired and a WiFi address on the same subnet, so
            # detection flaps between them, and hostNetwork pods (node-exporter,
            # CSI) keep whichever address was current when their status synced.
            "--node-ip=${cfg.selfLan}"
          ];
          # On reboot/poweroff, kubelet stops pods and tears their volumes down
          # while iscsid and the network are still up. Without this, containers
          # die in systemd's final kill spree, after the iSCSI path is gone.
          gracefulNodeShutdown = {
            enable = true;
            shutdownGracePeriod = "90s";
            shutdownGracePeriodCriticalPods = "30s";
          };
          # The kubelet caps the kubepods cgroup at capacity minus these, so
          # pods filling up their cap reclaim among themselves instead of
          # pushing k3s, sshd and the kernel out. Sized on the 16 GiB agents:
          # k3s.service holds ~450 MiB anonymous plus ~16 MiB per
          # containerd-shim; the system share covers ~700 MiB of unreclaimable
          # kernel slab (DRBD included), nix-daemon peaks of ~700 MiB during a
          # deploy and login sessions.
          extraKubeletConfig = {
            kubeReserved.memory = lib.mkDefault "1Gi";
            systemReserved.memory = lib.mkDefault "1Gi";
          };
        };

        # When the host side itself runs short, reclaim takes pod pages before
        # the services that keep the node reachable. sshd.service holds the
        # listener and the pre-auth children (a starved node times out in the
        # banner exchange), user.slice the session after login. sshd gets a
        # hard floor, which counts only if every ancestor has one too.
        # NixOS ships no system.slice unit file, so a full definition here
        # would become one, with default dependencies. A drop-in only adds
        # these properties, as `systemctl set-property` does.
        systemd.slices.system = {
          overrideStrategy = "asDropin";
          sliceConfig = {
            MemoryMin = "64M";
            MemoryLow = lib.removeSuffix "i" config.services.k3s.extraKubeletConfig.kubeReserved.memory;
          };
        };
        systemd.slices.user.sliceConfig.MemoryLow = "256M";
        systemd.services.sshd.serviceConfig.MemoryMin = "64M";

        # Last resort against thrashing when the reserves above still run out:
        # kill early instead of minutes of reclaim. earlyoom picks the highest
        # oom_score, and the kubelet gives pod processes the highest
        # oom_score_adj, so pods go first; --avoid keeps the node's own daemons
        # out of reach regardless. Names are matched as the kernel stores them,
        # cut to 15 characters; tailscaled runs under its Nix wrapper's name.
        services.earlyoom = {
          enable = true;
          freeMemThreshold = 5;
          extraArgs = [
            "--avoid"
            "^(k3s-server|k3s-agent|containerd|containerd-shim|sshd|sshd-session|\\.tailscaled-wra|iscsid|systemd.*)$"
          ];
        };

        # kubelet delays shutdown with a logind inhibitor lock, which logind caps
        # at InhibitDelayMaxSec (default 5s). Set it here, else kubelet rewrites
        # logind config under /etc at runtime to raise it.
        services.logind.settings.Login.InhibitDelayMaxSec =
          config.services.k3s.gracefulNodeShutdown.shutdownGracePeriod;

        # k3s reads registries.yaml only at start. Restart when the encrypted
        # secrets file changes so password rotation and secret edits take effect
        # (structural edits to the template above are rare -> restart by hand).
        # Never let one deploy restart k3s on the server and the agents together:
        # see docs/adr/0008-k3s-rolling-reboots.md.
        systemd.services.k3s.restartTriggers = [
          config.sops.secrets.oci-registry-password.sopsFile
        ];

        # Hands-on check whether the next-boot generation needs a reboot.
        environment.systemPackages = [
          (pkgs.writeShellApplication {
            name = "k3s-reboot-required";
            text = builtins.readFile ./k3s-reboot-required.sh;
          })
        ];

        # synology-csi's node plugin needs iscsiadm on the host.
        services.openiscsi = {
          enable = true;
          name = "iqn.2005-03.org.open-iscsi:${config.networking.hostName}";
          # How long I/O waits for a lost session to return before it fails up
          # to the filesystem. At the default (120s) a NAS reboot outlasts it,
          # btrfs on the LUN aborts its transaction and stays forced read-only
          # until a node-level remount. Waiting longer turns a NAS reboot into a
          # stall that resumes on its own. iscsid.conf seeds only new node
          # records; iscsi-replacement-timeout below updates the rest.
          extraConfig = "node.session.timeo.replacement_timeout = ${toString iscsiReplacementTimeout}";
        };

        # synology-csi rediscovers targets with `--op new`, which keeps saved
        # node records and their old timeout across every relogin. Rewrite the
        # records, and the live sessions' recovery_tmo, which is the same
        # timeout as the kernel applies it.
        systemd.services.iscsi-replacement-timeout = {
          description = "Apply the iSCSI replacement timeout to saved records and live sessions";
          after = [ "iscsid.service" ];
          wants = [ "iscsid.service" ];
          wantedBy = [ "multi-user.target" ];
          path = [ config.services.openiscsi.package ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = ''
            # 21 (ISCSI_ERR_NO_OBJS_FOUND): no saved records yet.
            iscsiadm -m node -o update -n node.session.timeo.replacement_timeout -v ${toString iscsiReplacementTimeout} || [[ $? == 21 ]]
            shopt -s nullglob
            rc=0
            for tmo in /sys/class/iscsi_session/session*/recovery_tmo; do
              # A session that logged out since the glob is gone, not failed.
              echo ${toString iscsiReplacementTimeout} > "$tmo" || [[ ! -e $tmo ]] || rc=1
            done
            exit "$rc"
          '';
        };

        # Piraeus (LINSTOR + DRBD) replicates volumes across the nodes' local
        # disks. NixOS ships the module, so the satellite's module-loader init
        # container, which compiles DRBD against distro kernel headers, is
        # removed in myks-homelab and the host loads it instead. LINSTOR manages
        # DRBD through drbdsetup and refuses a module that would call out to a
        # usermode helper.
        boot = {
          extraModulePackages = [ config.boot.kernelPackages.drbd ];
          kernelModules = [
            "drbd"
            "drbd_transport_tcp"
          ];
          extraModprobeConfig = "options drbd usermode_helper=disabled";
        };

        # nixpkgs enables both iscsid.service and iscsid.socket but orders
        # neither against the other. On boot sockets.target settles first, so
        # the socket wins; on a switch both are started together and if the
        # service wins, systemd refuses the socket ("service already active")
        # and activation exits non-zero.
        systemd.services.iscsid.after = [ "iscsid.socket" ];

        # The plugin execs `env iscsiadm` with the container's PATH
        # (/usr/sbin:/sbin:...), which misses NixOS's /run/current-system/sw/bin.
        # Bridge the binary onto /usr/bin — on PATH and the one FHS bin dir NixOS
        # populates. Without this, iscsiadm is installed but `env` can't find it.
        systemd.tmpfiles.rules = [
          "L+ /usr/bin/iscsiadm - - - - /run/current-system/sw/sbin/iscsiadm"
        ];

        # Native rather than a cluster DaemonSet, so SMART's raw disk access needs
        # no privileged pod. vmagent scrapes it through a static target.
        services.prometheus.exporters.smartctl = {
          enable = true;
          openFirewall = true;
          # Autodiscovery would also probe the synology-csi iSCSI LUNs, which
          # show up as sdX next to a SATA boot disk.
          devices = lib.mapAttrsToList (_: disk: disk.device) config.disko.devices.disk;
        };

        # Open kubelet (server -> agent), metrics and flannel VXLAN, and trust the CNI/overlay interfaces.
        networking.firewall = {
          allowedTCPPorts = [
            10250
            19100
            9100
            # synology-csi controller sidecar metrics (provisioner, attacher). The
            # controller runs on the host network on whichever node it lands, and
            # vmagent scrapes it from another node.
            9820
            9821
          ];
          # Piraeus satellites run on the host network. Only cluster nodes may
          # reach them: the LINSTOR controller on 3367 (TLS), vmagent on 9942
          # (drbd-reactor metrics), and peers on 7000-7999 (DRBD replication,
          # LINSTOR's default port range, unencrypted).
          #
          # Pods arrive through the trusted cni0, and the controller and
          # vmagent need that path to this node's satellite. Pods therefore can
          # still reach 3367, where the satellite trusts only LINSTOR's internal
          # CA, and 9942, which serves read-only metrics. No pod needs DRBD, so
          # its ports are dropped for pod traffic in mangle: before any filter
          # table ACCEPT (k3s inserts its own chains there), and before Flannel
          # masquerades traffic for another node to this node's address, which
          # that node accepts. mangle INPUT and FORWARD come after DNAT, so a
          # Service in front of the ports does not bypass the drop.
          extraCommands = ''
            for ip in ${toString k3sNodeAddresses}; do
              iptables -A nixos-fw -p tcp -s "$ip" -m multiport --dports 3367,9942,7000:7999 -j nixos-fw-accept
            done
            # Reloads rerun this without taking the drop down first: a reload's
            # temporary drop covers only INPUT. The chain is replaced in one
            # commit and each jump added once. Stopping the firewall leaves it.
            iptables-restore -w --noflush <<EOF
            *mangle
            :k3s-pod-drbd - [0:0]
            -A k3s-pod-drbd -m addrtype --dst-type LOCAL -j DROP
            ${lib.concatMapStrings (ip: "-A k3s-pod-drbd -d ${ip} -j DROP\n") k3sNodeAddresses}COMMIT
            EOF
            for hook in INPUT FORWARD; do
              for iface in cni0 flannel.1; do
                iptables -t mangle -C "$hook" -i "$iface" -p tcp --dport 7000:7999 -j k3s-pod-drbd 2>/dev/null ||
                  iptables -t mangle -I "$hook" -i "$iface" -p tcp --dport 7000:7999 -j k3s-pod-drbd
              done
            done
          '';
          allowedUDPPorts = [ 8472 ];
          trustedInterfaces = [
            "flannel.1"
            "cni0"
          ];
        };
      };
    };
}
