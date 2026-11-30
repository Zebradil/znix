{ inputs, ... }:
{
  # Not `follows`-ing nixpkgs: blebridge builds static-musl binaries through
  # crane + pkgsCross with hand-tuned RUSTFLAGS (see its flake.nix).
  # Repointing that at znix's nixpkgs risks breaking the cross toolchain for no
  # runtime gain -- the result is a single statically linked file either way.
  flake-file.inputs.blebridge.url = "github:Zebradil/blebridge";

  # blebridge: bridges the BLE FTMS treadmill to ANT+ watches and, given a
  # second advertising-capable Bluetooth adapter, to mobile apps. With a single
  # adapter it runs in Degraded Mode: App Endpoint off, ANT+ bridging intact.
  #
  # Deployed as a native systemd unit rather than the container the upstream
  # repo ships. blebridge's ADR 0001 keeps Docker so *other users* can run it;
  # it never required the owner's own host to.
  flake.modules.nixos.blebridge =
    { pkgs, ... }:
    let
      arch = if pkgs.stdenv.hostPlatform.isAarch64 then "arm64" else "amd64";
    in
    {
      hardware.bluetooth = {
        enable = true;
        powerOnBoot = true;
        # BLE central features blebridge relies on need the experimental API.
        settings.General.Experimental = true;
      };

      # ANT+ USB sticks are libusb userspace devices (no kernel driver). Grant
      # non-root raw access so an unprivileged service user could open them.
      # 0fcf:1008 = ANTUSB2, 0fcf:1009 = ANTUSB-m.
      services.udev.extraRules = ''
        SUBSYSTEM=="usb", ATTRS{idVendor}=="0fcf", ATTRS{idProduct}=="1008", MODE="0660", GROUP="dialout", TAG+="uaccess"
        SUBSYSTEM=="usb", ATTRS{idVendor}=="0fcf", ATTRS{idProduct}=="1009", MODE="0660", GROUP="dialout", TAG+="uaccess"
      '';

      systemd.services.blebridge = {
        description = "BLE FTMS treadmill bridge (ANT+ broadcaster + BLE app endpoint)";
        # An occasional crash should self-heal; a crash *loop* must not: every
        # start resets the Bluetooth dongle, and on toddler those USB resets
        # took Ethernet down with them (docs/hosts/toddler.md, DEFER-9). More
        # than 5 starts in an hour and systemd parks the unit in `failed` for
        # good -- recover with `systemctl reset-failed blebridge`. The window
        # is an hour, not the default 10s, so a slow loop (a crash every few
        # minutes) trips it too instead of resetting USB forever.
        unitConfig = {
          StartLimitIntervalSec = "1h";
          StartLimitBurst = 5;
        };
        wantedBy = [ "multi-user.target" ];
        # BlueZ owns org.bluez on the system bus; both BLE roles are D-Bus clients.
        after = [
          "bluetooth.service"
          "dbus.service"
        ];
        requires = [ "bluetooth.service" ];

        environment.RUST_LOG = "info";

        serviceConfig = {
          # bluetooth.service is "started" before bluetoothd finishes powering
          # the adapters (powerOnBoot). blebridge's own set_powered(true) then
          # collides with that and gets org.bluez.Error.Busy, failing the first
          # start of every boot. Wait until each adapter reports Powered; give
          # up after 20s and start anyway ("-": never block on a dead radio),
          # leaving the rest to Restart.
          ExecStartPre = "-${pkgs.writeShellScript "blebridge-wait-powered" ''
            shopt -s nullglob
            for _ in $(seq 20); do
              ready=1
              for dev in /sys/class/bluetooth/hci*; do
                hci=''${dev##*/}
                [[ $hci == *:* ]] && continue # connection nodes like hci0:256
                [[ $(${pkgs.systemd}/bin/busctl get-property org.bluez "/org/bluez/$hci" org.bluez.Adapter1 Powered 2>/dev/null) == "b true" ]] || ready=0
              done
              ((ready)) && exit 0
              sleep 1
            done
            echo "adapters not powered after 20s, starting anyway" >&2
            exit 1
          ''}";
          # x86_64-linux attributes holding static-musl binaries for each
          # target arch, so an x86_64 deployer builds either natively with no
          # emulation.
          ExecStart = "${inputs.blebridge.packages.x86_64-linux."blebridge-${arch}"}/bin/blebridge";

          # ponytail: runs as root, as the container did. The BlueZ D-Bus policy
          # grants send_interface for GattCharacteristic1/GattDescriptor1/
          # LEAdvertisement1 to user="root" only, so an unprivileged unit needs a
          # bespoke org.bluez policy drop-in. Add one (plus the `dialout` group
          # for raw ANT+ USB) if this ever grows beyond a single-purpose appliance.
          #
          # No CapabilityBoundingSet yet: the container ran with docker's default
          # set plus NET_ADMIN, and guessing the minimum here trades a working
          # deploy for a silent startup failure on a headless box. Tighten toward
          # CAP_NET_ADMIN once the service is proven up.
          NoNewPrivileges = true;
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          ProtectKernelTunables = true;
          ProtectKernelModules = true;
          ProtectControlGroups = true;

          # Crash-only, per blebridge's ADR 0001: subsystems retry transient
          # errors themselves and anything unexpected exits the process. So a
          # non-zero exit is worth retrying: a boot race (hci0 not yet up, ANT+
          # stick not yet enumerated) clears on the next attempt. The rate limit
          # above is what stops that from becoming a loop.
          Restart = "on-failure";
          RestartSec = 30;

          # ponytail: mirrors the container's `mem_limit: 64m`, so a leak cannot
          # starve the host's real services. Raise it if the bridge starts
          # getting killed under load.
          MemoryMax = "64M";
        };
      };
    };
}
