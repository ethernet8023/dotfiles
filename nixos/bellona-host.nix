# nixos/bellona-host.nix -- the ONLY part of ethie's homelab that runs in
# dahlia's host system. everything that serves or stores her data runs inside
# the `ethie-homelab` nspawn container (nixos/bellona-container.nix), which is
# built from THIS flake as nixosConfigurations.ethie-homelab and updated with
# `nixos-container update`. dahlia's flake never evaluates her modules, and her
# rebuilds never touch dahlia's generation.
#
# what has to stay here, and why:
#   - the ZFS pool: the kernel module, /dev access and pool import are host
#     facts. datasets are created here; ownership is fixed inside the container
#     (see the ethie-tank-ownership unit there) because that is where the uids
#     of the services that write to them are allocated.
#   - the firewall: the container shares the host's netns (privateNetwork =
#     false), so there is exactly one ruleset and it is this one. that shared
#     netns is also what keeps caddy on the LAN address and every
#     "trust Remote-User only from 127.0.0.1" promise intact.
#   - the container declaration, its bind mounts and its ordering on tank.mount.
#   - hermes-archive: it reads the host's /home/ethernet and rsyncs from the
#     other machines, so it belongs on the host even though it writes to /tank.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.me.bellona;
  disk = "/dev/disk/by-id/usb-WD_easystore_264D_504C473130543350-0:0";
  container = "ethie-homelab";
in
{
  imports = [
    ./bellona-options.nix
    ./bellona-ids.nix
  ];

  config = lib.mkIf cfg.enable {
    boot.enableContainers = true;

    # pinned: the container pins the same uid, and /srv/rekordbox, /tank/vault,
    # /tank/rekordbox and /tank/traces are written from both sides.
    users.users.ethernet.uid = 1001;

    age.secrets.restic-password = {
      file = ../secrets/restic-password.age;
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
      '';
    };

    # appdata that the container reaches through a bind mount.
    systemd.tmpfiles.rules = [
      "d /srv/rekordbox 0700 ethernet users -"
    ];

    # ── the container ─────────────────────────────────────────────────────
    # flake mode: dahlia's flake declares the shell (netns, mounts, autostart)
    # and nothing else. the container's system is fetched from this flake by
    # `nixos-container update ethie-homelab`, so deploying her services never
    # requires a host switch, a flake.lock bump, or a rebuild of dahlia's config.
    containers.${container} = {
      autoStart = true;
      ephemeral = false;
      privateNetwork = false;
      restartIfChanged = true;
      # the unit is Type=notify and only goes active once the container's systemd
      # signals ready, which means every boot-time oneshot inside is on the
      # critical path. the 1min default is not enough for immich + jellyfin +
      # HA starting cold: a timeout kills the container mid-boot and it
      # restarts into the same state forever.
      timeoutStartSec = "10min";
      # declarative `config` mode, not `flake`: the container's system is part of
      # dahlia's closure, so `nixos-rebuild switch` builds it, activates it and
      # rolls it back with the host generation -- no github fetch on the box, no
      # `nixos-container update`, and `deploy-fleet` can push the whole closure
      # from luna instead of making bellona build it over a flaky link.
      #
      # it evaluates with the HOST's nixpkgs, which is what these services run
      # today, so the immich db, forgejo repos, HA config and authelia db keep
      # their versions and do not migrate. a separate pin is one line if that is
      # ever wanted: containers.ethie-homelab.nixpkgs = <path>.
      config = ./bellona-container.nix;
      # binding a device node into the container is not enough: the unit's
      # device cgroup denies it unless DeviceAllow names it too, and open()
      # then fails with EPERM -- rclone's `fusermount3: failed to open
      # /dev/fuse: Operation not permitted`. jellyfin's vaapi hits the same wall
      # on /dev/dri and silently falls back to software encoding.
      allowedDevices = [
        {
          node = "/dev/fuse";
          modifier = "rwm";
        }
        {
          node = "/dev/dri";
          modifier = "rwm";
        }
      ];
      bindMounts =
        let
          rw = p: {
            hostPath = p;
            isReadOnly = false;
          };
        in
        lib.genAttrs [
          # every service's state dir, at its own path, so the databases, the
          # forge repos, the dashboards and the HA config that already exist keep
          # working. uids are pinned in nixos/bellona-ids.nix so the files these
          # services already own stay owned by them.
          "/var/lib/acme"
          "/var/lib/authelia-main"
          "/var/lib/beets"
          "/var/lib/caddy"
          "/var/lib/forgejo"
          "/var/lib/grafana"
          "/var/lib/hass"
          "/var/lib/immich"
          "/var/lib/jellyfin"
          "/var/lib/mosquitto"
          "/var/lib/navidrome"
          "/var/lib/private/victoriametrics"
          "/var/lib/slskd"
          "/home/ethernet/.config/syncthing"
          # the pool, whole. one mount, and every dataset (including ones created
          # later) is visible inside; rclone-debrid mounts its FUSE filesystem on
          # /tank/debrid inside the container's own mount namespace.
          "/tank"
          "/srv/rekordbox"
        ] rw
        // {
          # agenix inside the container decrypts with this. bound to
          # /agenix-identity rather than /run/agenix-identity because systemd
          # mounts a fresh tmpfs on /run in the container, which would shadow a
          # bind made there.
          "/agenix-identity/id_ed25519" = {
            hostPath = "/home/ethernet/.ssh/id_ed25519";
            isReadOnly = true;
          };
          # jellyfin's vaapi, rclone's FUSE, and zpool for homelab-api's machine card.
          "/dev/dri" = {
            hostPath = "/dev/dri";
            isReadOnly = true;
          };
          "/dev/fuse" = {
            hostPath = "/dev/fuse";
            isReadOnly = false;
          };
          "/dev/zfs" = {
            hostPath = "/dev/zfs";
            isReadOnly = false;
          };
        };
    };

    # the pool has to be imported before the container starts: /tank is bind
    # mounted at nspawn time, and every service inside assumes it is there.
    systemd.services."container@${container}" = {
      after = [ "tank.mount" ];
      requires = [ "tank.mount" ];
      preStart = lib.mkBefore ''
        mkdir -p /var/lib/nixos-containers/${container}/agenix-identity
      '';
    };

    # ── firewall ──────────────────────────────────────────────────────────
    # this is the whole "only forwarding ports" surface. the router forwards
    # just 443; everything else here is LAN/tailnet reachable only.
    networking.firewall.allowedTCPPorts = [
      139
      443
      445
      8091
      9100
      50300
    ];

    # ssh and the forge's git-over-ssh are scoped rather than merely allowed:
    # nixpkgs' iptables backend has no extraInputRules (nftables-only), and
    # extraCommands runs AFTER the per-port accepts, so insert at the head of
    # nixos-fw. `-w` takes the xtables lock the firewall script also holds;
    # `nixos-fw-refuse` sends a reset so clients fail fast instead of hanging.
    # both blocks are dport-scoped, so they cannot shadow each other.
    networking.firewall.extraCommands = ''
      iptables -w -I nixos-fw 1 -p tcp --dport 22 -s 192.168.2.0/24 -j nixos-fw-accept
      iptables -w -I nixos-fw 2 -p tcp --dport 22 -s 100.64.0.0/10 -j nixos-fw-accept
      iptables -w -I nixos-fw 3 -p tcp --dport 22 -s 127.0.0.0/8 -j nixos-fw-accept
      iptables -w -I nixos-fw 4 -p tcp --dport 22 -j nixos-fw-refuse
      ip6tables -w -I nixos-fw 1 -p tcp --dport 22 -s fd7a:115c:a1e0::/48 -j nixos-fw-accept
      ip6tables -w -I nixos-fw 2 -p tcp --dport 22 -s fe80::/10 -j nixos-fw-accept
      ip6tables -w -I nixos-fw 3 -p tcp --dport 22 -s ::1/128 -j nixos-fw-accept
      ip6tables -w -I nixos-fw 4 -p tcp --dport 22 -j nixos-fw-refuse
      iptables -w -I nixos-fw 1 -p tcp --dport 2222 -s 192.168.2.0/24 -j nixos-fw-accept
      iptables -w -I nixos-fw 2 -p tcp --dport 2222 -s 100.64.0.0/10 -j nixos-fw-accept
      iptables -w -I nixos-fw 3 -p tcp --dport 2222 -s 127.0.0.0/8 -j nixos-fw-accept
      iptables -w -I nixos-fw 4 -p tcp --dport 2222 -j nixos-fw-refuse
      ip6tables -w -I nixos-fw 1 -p tcp --dport 2222 -s fd7a:115c:a1e0::/48 -j nixos-fw-accept
      ip6tables -w -I nixos-fw 2 -p tcp --dport 2222 -s fe80::/10 -j nixos-fw-accept
      ip6tables -w -I nixos-fw 3 -p tcp --dport 2222 -s ::1/128 -j nixos-fw-accept
      ip6tables -w -I nixos-fw 4 -p tcp --dport 2222 -j nixos-fw-refuse
    '';

    # ── host-side backup ──────────────────────────────────────────────────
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
    systemd.services.restic-backups-tank.after = [ "tank.mount" ];
    systemd.services.restic-backups-tank.requires = [ "tank.mount" ];

    # ── Hermes session archive ────────────────────────────────────────────
    # "every trace" = every Hermes home. phobos/deimos do not run Hermes, so
    # the sources are the boxes that do. hardlink snapshots keep daily copies
    # cheap on ZFS; nothing is ever deleted. host-side: it reads
    # /home/ethernet/.ethernet-hermes and rsyncs from the other machines.
    systemd.services.hermes-archive = {
      description = "snapshot Hermes homes to tank/traces";
      after = [
        "network.target"
        "tank.mount"
      ];
      requires = [ "tank.mount" ];
      serviceConfig = {
        Type = "oneshot";
        User = "ethernet";
        Group = "users";
      };
      script = ''
        set -u
        stamp=$(${pkgs.coreutils}/bin/date +%Y%m%d-%H%M%S)
        snap_local() {
          base=/tank/traces/hermes/bellona
          ${pkgs.coreutils}/bin/mkdir -p "$base"
          prev=$(${pkgs.findutils}/bin/find "$base" -mindepth 1 -maxdepth 1 -type d | ${pkgs.coreutils}/bin/sort | ${pkgs.coreutils}/bin/tail -n1)
          dest="$base/$stamp"
          if [ -n "$prev" ]; then
            ${pkgs.rsync}/bin/rsync -a --link-dest="$prev" /home/ethernet/.ethernet-hermes/ "$dest/"
          else
            ${pkgs.rsync}/bin/rsync -a /home/ethernet/.ethernet-hermes/ "$dest/"
          fi
        }
        snap_remote() {
          host=$1
          target=$2
          path=$3
          base=/tank/traces/hermes/$host
          ${pkgs.coreutils}/bin/mkdir -p "$base"
          prev=$(${pkgs.findutils}/bin/find "$base" -mindepth 1 -maxdepth 1 -type d | ${pkgs.coreutils}/bin/sort | ${pkgs.coreutils}/bin/tail -n1)
          dest="$base/$stamp"
          if [ -n "$prev" ]; then
            ${pkgs.rsync}/bin/rsync -a --link-dest="$prev" \
              -e "${pkgs.openssh}/bin/ssh -F none -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=8" \
              "$target:$path/" "$dest/" || true
          else
            ${pkgs.rsync}/bin/rsync -a \
              -e "${pkgs.openssh}/bin/ssh -F none -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=8" \
              "$target:$path/" "$dest/" || true
          fi
        }
        snap_local
        snap_remote luna ethie@luna.local /home/ethie/.hermes
        snap_remote hermes ethie@hermes.local /home/ari/.hermes
        snap_remote iris ethernet@iris.local /Users/ethernet/.hermes
      '';
    };
    systemd.timers.hermes-archive = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "04:00";
        Persistent = true;
      };
    };

    # ── the hermes webapp is a home-manager setting, so it stays host-side ──
    home-manager.users.ethernet.services.hermes-agent.settings = {
      webapp = {
        enabled = true;
        host = "127.0.0.1";
        port = 9120;
        public_url = "https://hermes.${cfg.domain}";
      };
      dashboard = {
        public_url = "https://hermes.${cfg.domain}";
        # the gate itself is OIDC against authelia (the bundled `self-hosted`
        # dashboard-auth provider: authorization-code + PKCE, public client), so
        # the login page is a "sign in with authelia" button rather than a
        # password form. basic_auth stays as break-glass -- it registers without
        # touching the network, so the dashboard still binds when authelia is
        # unreachable, and a tailnet-only visit can fall back to it.
        oauth.self_hosted = {
          issuer = "https://auth.${cfg.domain}";
          client_id = "hermes";
          scopes = "openid profile email groups offline_access";
        };
        basic_auth = {
          username = "ethernet";
          password = "6ace516154cafabd93fd8fd3";
        };
      };
    };
  };
}
