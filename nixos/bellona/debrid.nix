# debrid: Real-Debrid's own WebDAV mounted read-only on tank, with jellyfin
# reading it as a library.
#
# no zurg: RD serves WebDAV itself at https://dav.real-debrid.com/ (username =
# account name, password = the WebDAV password from account settings). zurg's
# only real value over that is a movies/shows tree and no ~200-torrent display
# cap; both are worth adding later, neither is worth a pinned binary tonight.
#
# rclone does the mount because nothing else can read WebDAV as a filesystem.
# the credentials never enter the store: the config is written at start from
# agenix into /run.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.me.bellona;
  mountPoint = "/tank/debrid";
  rcloneConfig = "/run/rclone-debrid/rclone.conf";

  # ── jellyfin's SSO plugin, declaratively ────────────────────────────────
  # the catalog is a UI, but a plugin is only a folder of assemblies that the
  # server loads at boot: pin the release zip and symlink it into the plugins
  # dir instead of clicking Install. 9p4/jellyfin-plugin-sso was archived in
  # May 2026; this is the maintained fork that supports jellyfin 12 + authelia.
  jellyfinSso =
    pkgs.runCommand "jellyfin-plugin-sso-1.12.26"
      {
        src = pkgs.fetchurl {
          url = "https://github.com/be-nj/jellyfin-sso/releases/download/v1.12.26/jellyfin-sso_1.12.26.0.zip";
          hash = "sha256-Cj3WNDS6Dabak03IkyqtC7szJ/7GYzlADk0IHtg+3EM=";
        };
      }
      ''
        mkdir -p $out
        ${pkgs.unzip}/bin/unzip -q "$src" -d $out
      '';

  # its settings live in plugins/configurations/<plugin id>.xml, serialized by
  # XmlSerializer -- so element names are the plugin's C# property names and
  # anything omitted keeps its default. writing the provider id ourselves is
  # what makes authelia's redirect uri static: /sso/oidc/callback/jellyfin.
  #
  # this file is COPIED into place on every start rather than symlinked: the
  # plugin appends to <SeenGroups> on login and jellyfin saves with a plain
  # FileMode.Create, so a read-only file would throw inside the login path.
  # copy-on-start means nix wins at every boot and the plugin can still write
  # between boots.
  jellyfinSsoConfig = pkgs.writeText "jellyfin-sso-config.xml" ''
    <?xml version="1.0" encoding="utf-8"?>
    <PluginConfiguration xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xsd="http://www.w3.org/2001/XMLSchema">
      <Providers>
        <ProviderConfig>
          <Id>jellyfin</Id>
          <Name>Authelia</Name>
          <Enabled>true</Enabled>
          <Authority>https://auth.${cfg.domain}</Authority>
          <ClientId>jellyfin</ClientId>
          <ClientType>Public</ClientType>
          <Scopes>
            <string>openid</string>
            <string>profile</string>
            <string>email</string>
            <string>groups</string>
          </Scopes>
          <GroupsClaim>groups</GroupsClaim>
          <GroupsFromUserInfo>true</GroupsFromUserInfo>
          <CreateAccounts>true</CreateAccounts>
          <ManagePermissions>true</ManagePermissions>
          <BrandedLoginButton>true</BrandedLoginButton>
        </ProviderConfig>
      </Providers>
      <GroupMappings>
        <GroupMappingConfig>
          <Group>admins</Group>
          <ProviderIds>
            <string>jellyfin</string>
          </ProviderIds>
          <AllLibraries>true</AllLibraries>
          <IsAdministrator>true</IsAdministrator>
        </GroupMappingConfig>
      </GroupMappings>
      <Links />
      <SeenGroups>
        <string>admins</string>
      </SeenGroups>
      <RequireMappedGroup>true</RequireMappedGroup>
      <AddLoginButtonToBranding>true</AddLoginButtonToBranding>
      <InjectLoginButtonIntoForm>true</InjectLoginButtonIntoForm>
    </PluginConfiguration>
  '';
in
{
  config = lib.mkIf cfg.enable {
    age.secrets.real-debrid-webdav.file = ../../secrets/real-debrid-webdav.age;
    age.secrets.jellyfin-admin.file = ../../secrets/jellyfin-admin.age;

    # jellyfin runs as its own user and has to read a mount owned by root.
    environment.etc."fuse.conf".text = "user_allow_other\n";

    systemd.services.rclone-debrid = {
      description = "mount Real-Debrid WebDAV on ${mountPoint}";
      wantedBy = [ "multi-user.target" ];
      after = [
        "network-online.target"
        "zfs-mount.service"
      ];
      wants = [ "network-online.target" ];
      requires = [ "zfs-mount.service" ];
      before = [ "jellyfin.service" ];

      preStart = ''
        mkdir -p /run/rclone-debrid ${mountPoint}
        user=$(sed -n 's/^username=//p' ${config.age.secrets.real-debrid-webdav.path})
        pass=$(sed -n 's/^password=//p' ${config.age.secrets.real-debrid-webdav.path})
        cat > ${rcloneConfig} <<EOF
        [debrid]
        type = webdav
        url = https://dav.real-debrid.com/
        vendor = other
        user = $user
        pass = $(${pkgs.rclone}/bin/rclone obscure "$pass")
        EOF
      '';

      serviceConfig = {
        Type = "notify";
        ExecStart = lib.escapeShellArgs [
          "${pkgs.rclone}/bin/rclone"
          "mount"
          "debrid:"
          mountPoint
          "--config"
          rcloneConfig
          # writes, not full: jellyfin only reads, but rclone still needs a
          # place for its VFS metadata and for the range requests it turns into
          # cache files.
          "--vfs-cache-mode"
          "writes"
          "--vfs-cache-max-age"
          "24h"
          "--dir-cache-time"
          "1m"
          "--allow-other"
          "--read-only"
        ];
        ExecStop = "${pkgs.fuse}/bin/fusermount -uz ${mountPoint}";
        Restart = "on-failure";
        RestartSec = 10;
      };
    };

    services.jellyfin = {
      enable = true;
      openFirewall = false; # caddy is the only way in
      dataDir = "/var/lib/jellyfin";
      cacheDir = "/var/cache/jellyfin";
      # strix halo vaapi is uneven; if the iGPU refuses, jellyfin falls back to
      # cpu (32 cores) on its own. forceEncodingConfig keeps this declarative
      # instead of drifting in encoding.xml.
      hardwareAcceleration = {
        enable = true;
        type = "vaapi";
        device = "/dev/dri/renderD128";
      };
      forceEncodingConfig = true;
    };
    systemd.services.jellyfin.after = [ "rclone-debrid.service" ];
    systemd.services.jellyfin.wants = [ "rclone-debrid.service" ];

    # the plugin dir is copied, not symlinked: jellyfin writes meta.json into the
    # plugin's own folder (PluginManager.SaveManifest) when it loads it, and a
    # store path is read-only -- a symlink there kills startup with
    # "Read-only file system: .../plugins/sso-auth/meta.json". the copy is made
    # writable so it can do that, and the config is copied on every start -- see
    # the notes on jellyfinSsoConfig.
    #
    # a separate unit rather than jellyfin's preStart: the nixpkgs module's
    # preStart ends with `exit 0` when encoding.xml is already correct, so
    # anything appended to that script (mkAfter) never runs on a box whose
    # encoding config is settled -- which is every box after the first start.
    systemd.services.jellyfin-plugins = {
      description = "copy jellyfin's SSO plugin into a writable plugin dir";
      before = [ "jellyfin.service" ];
      after = [ "systemd-tmpfiles-setup.service" ];
      wantedBy = [ "jellyfin.service" ];
      # a restart of jellyfin has to re-copy, or the plugin keeps whatever the
      # last run left behind.
      partOf = [ "jellyfin.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = "jellyfin";
        Group = "jellyfin";
      };
      script = ''
        set -euo pipefail
        ${pkgs.coreutils}/bin/mkdir -p /var/lib/jellyfin/plugins/configurations
        ${pkgs.coreutils}/bin/rm -rf /var/lib/jellyfin/plugins/sso-auth
        ${pkgs.coreutils}/bin/cp -r ${jellyfinSso} /var/lib/jellyfin/plugins/sso-auth
        ${pkgs.coreutils}/bin/chmod -R u+w /var/lib/jellyfin/plugins/sso-auth
        ${pkgs.coreutils}/bin/install -m 0600 ${jellyfinSsoConfig} \
          /var/lib/jellyfin/plugins/configurations/f5538c3a-1bce-4b8c-b8a5-bc1a0fffdf27.xml
      '';
    };

    # the startup wizard, minus the clicking. jellyfin creates its own first
    # user at boot -- named after the service user, no password, admin -- and
    # the wizard's user step only renames it and sets a password. so this is two
    # API calls, not an insert: the db does not exist until jellyfin's migrations
    # have run, which is also why a derivation cannot own this row. the wizard
    # flag makes it a no-op afterwards, so a restart never fights an existing
    # password, and 403 is treated as done (an interrupted earlier run).
    systemd.services.jellyfin-bootstrap = {
      description = "name jellyfin's first admin and set its password";
      after = [ "jellyfin.service" ];
      requires = [ "jellyfin.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -euo pipefail
        api=http://127.0.0.1:8096
        info=
        for _ in $(${pkgs.coreutils}/bin/seq 1 90); do
          info=$(${pkgs.curl}/bin/curl -sf "$api/System/Info/Public" || true)
          [ -n "$info" ] && break
          ${pkgs.coreutils}/bin/sleep 2
        done
        [ -n "$info" ] || { echo "jellyfin never answered on $api" >&2; exit 1; }

        printf '%s' "$info" | ${pkgs.jq}/bin/jq -e '.StartupWizardCompleted == false' >/dev/null || exit 0

        pw=$(${pkgs.coreutils}/bin/cat ${config.age.secrets.jellyfin-admin.path})
        code=$(
          ${pkgs.jq}/bin/jq -nc --arg n admin --arg p "$pw" '{Name:$n,Password:$p}' |
            ${pkgs.curl}/bin/curl -s -o /dev/null -w '%{http_code}' -X POST \
              -H 'Content-Type: application/json' --data @- "$api/Startup/User"
        )
        case "$code" in
          204 | 403) ;;
          *)
            echo "Startup/User returned $code" >&2
            exit 1
            ;;
        esac
        ${pkgs.curl}/bin/curl -sf -o /dev/null -X POST "$api/Startup/Complete"
      '';
    };
  };
}
