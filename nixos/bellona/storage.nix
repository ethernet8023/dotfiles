# storage inside the container: the pool is created, imported and mounted by the
# host (nixos/bellona-host.nix) and reaches this system as a bind mount on
# /tank. this file is only the export layer on top of it -- the SMB shares and
# the credential that seeds samba's own passdb.
#
# no tank.mount gating here: /tank exists before this system's systemd starts.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.me.bellona;
in
{
  config = lib.mkIf cfg.enable {
    age.secrets.bellona-smb = {
      file = ../../secrets/bellona-smb.age;
      mode = "0400";
    };

    # appdata for the music importer; /tank is bulk data only.
    systemd.tmpfiles.rules = [
      "d /var/lib/beets 0750 ethernet users -"
    ];

    users.groups.media = { };
    users.users.ethernet.extraGroups = [ "media" ];

    services.samba = {
      enable = true;
      openFirewall = false; # the host owns the firewall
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
  };
}
