# storage: the 12.7T USB disk becomes a ZFS pool, appdata stays on the NVMe.
#
# the disk is a WD easystore on USB. that is fine for a homelab but it is not
# enterprise storage: a USB reset can suspend a pool. when the second disk
# arrives, `zpool attach tank <new>` turns this single-disk pool into a mirror
# in place (no rebuild, no downtime).
#
# the pool does not exist yet, so a oneshot creates it on the first boot after
# the switch. it is idempotent: `zpool list` short-circuits when tank is there.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.me.bellona;
  disk = "/dev/disk/by-id/usb-WD_easystore_264D_504C473130543350-0:0";
in
{
  config = lib.mkIf cfg.enable {
    age.secrets.bellona-smb = {
      file = ../../secrets/bellona-smb.age;
      mode = "0400";
    };
    age.secrets.restic-password = {
      file = ../../secrets/restic-password.age;
      mode = "0400";
    };

    # ZFS needs a stable host id; dahlia's flake does not set one.
    networking.hostId = lib.mkDefault "b3110a7e";

    boot.supportedFilesystems = [ "zfs" ];
    boot.kernelModules = [ "zfs" ];
    boot.zfs.extraPools = [ "tank" ];
    boot.zfs.forceImportRoot = false;
    services.zfs.autoScrub.enable = true;

    services.sanoid = {
      enable = true;
      templates.production = {
        hourly = 24;
        daily = 30;
        monthly = 6;
        yearly = 0;
        autosnap = true;
        autoprune = true;
      };
      datasets."tank" = {
        useTemplate = [ "production" ];
        recursive = true;
      };
    };

    systemd.services.bellona-tank-init = {
      description = "create the bellona tank pool and datasets";
      # DefaultDependencies=yes puts an implicit After=sysinit.target on this
      # unit; zfs-mount sits before local-fs, local-fs before systemd-update-done,
      # and sysinit after that, which closes a cycle. Run it without the
      # defaults and order it explicitly before the zfs units instead.
      wantedBy = [
        "zfs-import-tank.service"
        "zfs-mount.service"
      ];
      before = [
        "zfs-import-tank.service"
        "zfs-mount.service"
      ];
      unitConfig.DefaultDependencies = false;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -euo pipefail
        for _ in $(seq 1 30); do
          [ -e ${disk} ] && break
          sleep 1
        done
        ${pkgs.kmod}/bin/modprobe zfs || true
        if ! ${pkgs.zfs}/bin/zpool list -H tank >/dev/null 2>&1; then
          # pool may exist on disk but not be imported yet; try that first.
          if ! ${pkgs.zfs}/bin/zpool import -N -f -d ${disk} tank >/dev/null 2>&1; then
            ${pkgs.util-linux}/bin/wipefs -a ${disk}
            # zpool create refuses to auto-mount over a non-empty /tank;
            # services may have made /tank/logs or /tank/music already.
            ${pkgs.coreutils}/bin/mkdir -p /tank
            ${pkgs.findutils}/bin/find /tank -mindepth 1 -maxdepth 1 -exec ${pkgs.coreutils}/bin/rm -rf {} +
            ${pkgs.zfs}/bin/zpool create -f -o ashift=12 \
              -O compression=zstd -O atime=off -O xattr=sa tank ${disk}
          fi
        fi
        ${pkgs.zfs}/bin/zfs list tank/media >/dev/null 2>&1 || ${pkgs.zfs}/bin/zfs create -o mountpoint=/tank/media -o recordsize=1M tank/media
        ${pkgs.zfs}/bin/zfs list tank/photos >/dev/null 2>&1 || ${pkgs.zfs}/bin/zfs create -o mountpoint=/tank/photos -o recordsize=1M tank/photos
        ${pkgs.zfs}/bin/zfs list tank/music >/dev/null 2>&1 || ${pkgs.zfs}/bin/zfs create -o mountpoint=/tank/music -o recordsize=1M tank/music
        ${pkgs.zfs}/bin/zfs list tank/music/library >/dev/null 2>&1 || ${pkgs.zfs}/bin/zfs create -o mountpoint=/tank/music/library tank/music/library
        ${pkgs.zfs}/bin/zfs list tank/music/inbox >/dev/null 2>&1 || ${pkgs.zfs}/bin/zfs create -o mountpoint=/tank/music/inbox tank/music/inbox
        ${pkgs.zfs}/bin/zfs list tank/music/archive >/dev/null 2>&1 || ${pkgs.zfs}/bin/zfs create -o mountpoint=/tank/music/archive tank/music/archive
        ${pkgs.zfs}/bin/zfs list tank/rekordbox >/dev/null 2>&1 || ${pkgs.zfs}/bin/zfs create -o mountpoint=/tank/rekordbox tank/rekordbox
        ${pkgs.zfs}/bin/zfs list tank/traces >/dev/null 2>&1 || ${pkgs.zfs}/bin/zfs create -o mountpoint=/tank/traces tank/traces
        ${pkgs.zfs}/bin/zfs list tank/logs >/dev/null 2>&1 || ${pkgs.zfs}/bin/zfs create -o mountpoint=/tank/logs tank/logs
        ${pkgs.zfs}/bin/zfs list tank/vault >/dev/null 2>&1 || ${pkgs.zfs}/bin/zfs create -o mountpoint=/tank/vault -o recordsize=128K tank/vault
        ${pkgs.zfs}/bin/zfs list tank/backups >/dev/null 2>&1 || ${pkgs.zfs}/bin/zfs create -o mountpoint=/tank/backups tank/backups
        ${pkgs.zfs}/bin/zfs mount -a || true

        # datasets mount as root-owned; hand them to the services that write.
        if id immich >/dev/null 2>&1; then
          install -d -o immich -g immich -m 0750 /tank/photos
        fi
        install -d -o root -g media -m 0775 /tank/music/library /tank/music/inbox /tank/music/archive
        install -d -o ethernet -g users -m 0750 /tank/rekordbox /tank/vault
        if id loki >/dev/null 2>&1; then
          install -d -o loki -g loki -m 0750 /tank/logs/loki
        fi
        install -d -o root -g root -m 0755 /tank/backups
        install -d -o ethernet -g users -m 0755 /tank/traces
      '';
    };

    # appdata / DBs stay on the NVMe; only bulk data and logs live on tank.
    systemd.tmpfiles.rules = [
      "d /srv/rekordbox 0700 ethernet users -"
      "d /var/lib/beets 0750 ethernet users -"
    ];

    users.groups.media = { };
    users.users.ethernet.extraGroups = [ "media" ];

    services.samba = {
      enable = true;
      openFirewall = false;
      settings = {
        global = {
          "workgroup" = "WORKGROUP";
          "server string" = "bellona";
          "security" = "user";
          "map to guest" = "Bad User";
          # tailscale0 is here so the roaming machines (iris, hermes) can mount
          # the shares over the tailnet instead of needing a LAN address or an
          # ssh tunnel. still not the internet: only tailnet peers reach it.
          "interfaces" = "lo enp191s0 tailscale0";
          "bind interfaces only" = "yes";
          "server min protocol" = "SMB2";
        };
        music = {
          path = "/tank/music/library";
          "read only" = "yes";
          "browseable" = "yes";
          "valid users" = "ethernet";
          comment = "music library (read-only)";
        };
        # same directory as `music`, writable, for ingesting new material from
        # another machine (robocopy /Z from window). kept separate so the
        # read-only share stays read-only for rekordbox.
        "music-ingest" = {
          path = "/tank/music/library";
          "read only" = "no";
          "browseable" = "yes";
          "valid users" = "ethernet";
          "force user" = "ethernet";
          "create mask" = "0644";
          "directory mask" = "0755";
          comment = "music library (write side, for bulk ingest)";
        };
        rekordbox = {
          path = "/srv/rekordbox";
          "read only" = "no";
          "browseable" = "yes";
          "valid users" = "ethernet";
          "force user" = "ethernet";
          "create mask" = "0600";
          "directory mask" = "0700";
          comment = "rekordbox database (one writer at a time)";
        };
        vault = {
          path = "/tank/vault";
          "read only" = "no";
          "browseable" = "yes";
          "valid users" = "ethernet";
          "force user" = "ethernet";
          comment = "markdown knowledge vault";
        };
      };
    };

    # samba and the backup job need the pool mounted before they start.
    systemd.services.samba-smbd.after = [ "zfs-mount.service" ];
    systemd.services.samba-smbd.requires = [ "zfs-mount.service" ];
    systemd.services.samba-nmbd.after = [ "zfs-mount.service" ];
    systemd.services.samba-nmbd.requires = [ "zfs-mount.service" ];
    systemd.services.samba-winbindd.after = [ "zfs-mount.service" ];
    systemd.services.samba-winbindd.requires = [ "zfs-mount.service" ];
    systemd.services.restic-backups-tank.after = [ "zfs-mount.service" ];
    systemd.services.restic-backups-tank.requires = [ "zfs-mount.service" ];

    networking.firewall.allowedTCPPorts = [
      139
      445
    ];

    # samba keeps its own passdb; seed it from the same agenix credential file
    # the CIFS clients use. runs every activation, so the password stays in
    # sync with the secret.
    systemd.services.bellona-samba-passwd = {
      description = "set the SMB password for ethernet";
      after = [ "samba-smbd.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        EnvironmentFile = config.age.secrets.bellona-smb.path;
      };
      script = ''
        printf '%s\n%s\n' "$password" "$password" | ${pkgs.samba}/bin/smbpasswd -s -a ethernet
      '';
    };

    # local restic repo for now. swap the repository for an S3/B2 URL once the
    # offsite story exists; paths are the irreplaceable subset only.
    services.restic.backups.tank = {
      initialize = true;
      repository = "/tank/backups/restic";
      passwordFile = config.age.secrets.restic-password.path;
      paths = [
        "/tank/photos"
        "/tank/vault"
        "/tank/rekordbox"
        "/srv/rekordbox"
      ];
      timerConfig = {
        OnCalendar = "03:30";
        Persistent = true;
      };
    };
  };
}
