# the container system: nixosConfigurations.ethie-homelab, run as an nspawn
# container on dahlia's box.
#
# privateNetwork is false (declared on the host side), so this system shares the
# host's network namespace. that is deliberate: caddy keeps binding the LAN
# address, tailscale serve keeps reaching 127.0.0.1, and every service that
# trusts a proxy header only from loopback (navidrome, HA, forgejo, grafana, qbt)
# keeps its promise unchanged. the isolation this buys is CONFIG isolation --
# own /etc, own systemd, own users, own generation -- not a network boundary.
#
# the host side owns the pool, the firewall and the container declaration; see
# nixos/bellona-host.nix.
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
{
  imports = [
    inputs.agenix.nixosModules.default
    ./bellona-ids.nix
    ./bellona/default.nix
  ];

  boot.isNspawnContainer = true;

  system.stateVersion = "24.05";

  networking.hostName = "ethie-homelab";
  # the host's network stack is the only one; do not configure interfaces here.
  networking.useDHCP = false;
  # one netns means one ruleset: the host's nixos-fw. a second firewall inside
  # this system would rewrite the same iptables chains on every activation.
  networking.firewall.enable = false;

  # secrets are decrypted in here, not on the host, so the owner/mode agenix
  # sets match the uids of the services that read them. a separately-built
  # system allocates its own uids, so a host-decrypted /run/agenix would land
  # root-owned files next to service users with different ids.
  age.identityPaths = [ "/agenix-identity/id_ed25519" ];

  # pinned to the host's uid so files the host writes for ethernet
  # (/srv/rekordbox, /tank/vault, /tank/rekordbox, /tank/traces) stay readable
  # and writable from both sides. samba, syncthing and beets run as this user.
  users.users.ethernet = {
    uid = 1001;
    isNormalUser = true;
    extraGroups = [ "media" ];
  };

  # homelab-api shells out to `zpool list` for the machine card, and
  # /run/current-system/sw/bin inside this container is THIS generation, so the
  # binary has to be in it (the pool itself is still owned by the host).
  environment.systemPackages = [ pkgs.zfs ];

  # the pool is created and mounted by the host; this fixes ownership for the
  # services that live in here, using their own ids. runs before every service
  # that writes to /tank, and is idempotent.
  systemd.services.ethie-tank-ownership = {
    description = "own the tank datasets for the services in this container";
    wantedBy = [ "multi-user.target" ];
    before = [
      "immich-server.service"
      "immich-machine-learning.service"
      "navidrome.service"
      "slskd.service"
      "loki.service"
      "samba-smbd.service"
      "beets-import.service"
      "syncthing.service"
      "rclone-debrid.service"
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    path = [ pkgs.coreutils ];
    script = ''
      set -eu
      install -d -o immich -g immich -m 0750 /tank/photos
      install -d -o loki -g loki -m 0750 /tank/logs/loki
      install -d -o root -g media -m 0775 /tank/music/library /tank/music/inbox /tank/music/archive
      install -d -o ethernet -g users -m 0750 /tank/rekordbox /tank/vault
      install -d -o ethernet -g users -m 0755 /tank/traces
      install -d -o root -g root -m 0755 /tank/backups
    '';
  };
}
