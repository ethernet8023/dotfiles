# pinned ids, imported by both halves of the bellona split.
#
# the host owns these state directories today and the container binds them in at
# the same paths. a fresh NixOS allocates uids for users that do not pin one at
# activation time, from whatever is free -- so a separately-built container would
# land its services on different numbers and every bind-mounted file would look
# foreign to them. pinning the current on-box values keeps the host side a no-op,
# makes the bind mounts work, and makes a rollback work too.
#
# the values were read off the box before the split; grafana/hass/mosquitto/caddy
# already come from nixpkgs' fixed ids and are restated only so the list is
# complete. declaring the users here also keeps them on the host, where the
# container's bind mounts point at directories they own.
{ lib, ... }:
{
  users.users.ethernet.uid = 1001;

  users.users.immich = {
    uid = 989;
    group = "immich";
    isSystemUser = true;
  };
  users.groups.immich.gid = 985;

  users.users.loki = {
    uid = 983;
    group = "loki";
    isSystemUser = true;
  };
  users.groups.loki.gid = 977;

  users.users.slskd = {
    uid = 986;
    group = "media";
    isSystemUser = true;
  };
  users.users.navidrome = {
    uid = 988;
    group = "media";
    isSystemUser = true;
  };
  users.groups.media.gid = 976;

  users.users.jellyfin = {
    uid = 981;
    group = "jellyfin";
    isSystemUser = true;
  };
  users.groups.jellyfin.gid = 974;

  users.users.forgejo = {
    uid = 979;
    group = "forgejo";
    isSystemUser = true;
  };
  users.groups.forgejo.gid = 972;

  users.users.authelia-main = {
    uid = 984;
    group = "authelia-main";
    isSystemUser = true;
  };
  users.groups.authelia-main.gid = 979;

  users.users.acme = {
    uid = 985;
    group = "acme";
    isSystemUser = true;
  };
  users.groups.acme.gid = 980;

  users.users.caddy = {
    uid = 239;
    group = "caddy";
    isSystemUser = true;
  };
  users.groups.caddy.gid = 239;

  users.users.grafana = {
    uid = 196;
    group = "grafana";
    isSystemUser = true;
  };
  users.groups.grafana.gid = 978;

  users.users.hass = {
    uid = 286;
    group = "hass";
    isSystemUser = true;
  };
  users.groups.hass.gid = 286;

  users.users.mosquitto = {
    uid = 246;
    group = "mosquitto";
    isSystemUser = true;
  };
  users.groups.mosquitto.gid = 246;

  # victoriametrics and glance are DynamicUser, so systemd picks their uid by
  # name hash rather than by this file. /var/lib/private/victoriametrics is
  # bind-mounted anyway; if the hash lands elsewhere the journal says so and the
  # data directory needs one chown (the metrics history is the only real loss).
  system.stateVersion = lib.mkDefault "24.05";
}
