{ inputs, ... }:
{
  # toddler: Raspberry Pi 3B+ LAN appliance (aarch64). Headless.
  # See docs/hosts/toddler.md and docs/adr/0001-toddler-appliance-host.md.
  flake.modules.nixos.toddler =
    { pkgs, ... }:
    {
      imports = with inputs.self.modules.nixos; [
        iperf3-server
        nix-settings # kasha binary cache substituter — avoids emulated rebuilds
        openssh
        pki
        ftms-bridge
        suok # lean admin user
        toddler-hardware
      ];

      networking = {
        hostName = "toddler";
        # Wired eth0, DHCP; IP pinned to 192.168.0.20 by a router reservation for
        # MAC b8:27:eb:87:9a:96. WiFi intentionally unused.
        interfaces.eth0.useDHCP = true;
        # ponytail: the host resolves via a public upstream, not itself or the
        # router, to avoid a circular dependency when AdGuard is down or rebuilding.
        nameservers = [ "9.9.9.9" ];
      };

      # The App Endpoint has to advertise from the onboard Broadcom radio.
      # The ASUS BT500's RTL8761BU never sends LE Enhanced Connection Complete
      # for connections to its own extended advertisement, so the kernel drops
      # every ACL from the phone and GATT is dead air. On this board it is worse
      # than useless: left to auto-assign with both radios present, ftms-bridge
      # put the App Endpoint on hci1 and the link threw "hci1: Unexpected
      # advertising set terminated event" followed by a dwc2 USB reset. A 3B+
      # carries its Ethernet on that same USB bus, so the box dropped off the
      # LAN and wedged seconds into every boot.
      #
      # Only the App side is pinned: the Link then takes whatever is left
      # (`not_app` in ftms-bridge's assign_adapters), so the dongle may renumber
      # freely while hci0, the UART chip, never does.
      systemd.services.ftms-bridge.environment.FTMS_BRIDGE_APP_ADAPTER = "hci0";

      system.stateVersion = "25.11";

      # No ZFS on this appliance; adopt the 26.11 default explicitly to silence the
      # forceImportRoot deprecation warning (the zfs module is pulled in by the
      # sd-image profile even though no zfs pool is used).
      boot.zfs.forceImportRoot = false;

      # Fleet norm: no resolved stub listener.
      services.resolved.enable = false;

      # Minimal locale/timezone. Deliberately NOT the shared `locale` module: it
      # pulls geoclue2 + automatic-timezoned (network location service), unwanted
      # on a headless appliance.
      time.timeZone = "Europe/Berlin";
      i18n.defaultLocale = "en_US.UTF-8";

      environment.systemPackages = with pkgs; [
        htop
        btop
        ncdu
        iotop-c
      ];
    };
}
