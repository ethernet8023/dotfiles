let
  keys = import ../ssh-pubkeys.nix;
in
{
  "ethie-passwd.age" = {
    publicKeys = [
      keys.luna
      keys.hermes
    ];
  };
  "netrc.age" = {
    publicKeys = keys.home-devices;
  };
  # vanta device monitor, luna + hermes only (nixos/vanta/module.nix)
  "vanta.age" = {
    publicKeys = [
      keys.luna
      keys.hermes
    ];
  };

  # shared hermes gateway session token: bellona's dashboard backend validates
  # it, and the desktops presenting it read their copy via age on each host.
  # see home-manager/hosts/bellona.nix (backend.sessionTokenFile).
  "hermes-gateway-token.age" = {
    publicKeys = keys.home-devices ++ [ keys.bellona-user ];
  };

  # the CIBC sign-on: `username=` (the card number) + `password=`, read by
  # cctrack on bellona through CCTRACK_LOGIN_FILE (home-manager/hosts/bellona.nix).
  # a file rather than the Bitwarden CLI because a systemd unit has no vault to
  # unlock, and this way the password never touches argv or the nix store.
  "cctrack-cibc.age" = {
    publicKeys = keys.home-devices ++ [ keys.bellona-user ];
  };

  # the Wealthsimple sign-on: `username=` (the email) + `password=`, read by
  # cctrack on bellona through CCTRACK_WS_LOGIN_FILE. same reasoning as the CIBC
  # file above -- the unit has no vault to unlock, and the password stays out of
  # argv and the store.
  "wealthsimple.age" = {
    publicKeys = keys.home-devices ++ [ keys.bellona-user ];
  };

  # bellona homelab. every one of these is encrypted to ethie's devices plus
  # her user key on bellona, so luna can decrypt them for verification and the
  # box can read them at activation.
  "authelia-jwt.age" = {
    publicKeys = keys.home-devices ++ [ keys.bellona-user ];
  };
  "authelia-storage-key.age" = {
    publicKeys = keys.home-devices ++ [ keys.bellona-user ];
  };
  "authelia-session-secret.age" = {
    publicKeys = keys.home-devices ++ [ keys.bellona-user ];
  };
  # scoped Cloudflare API token (Zone.DNS edit on packet.dog only), read by
  # security.acme for the DNS-01 wildcard.
  "cloudflare-dns-token.age" = {
    publicKeys = keys.home-devices ++ [ keys.bellona-user ];
  };
  # one SMB credential file: `username=ethernet` + `password=...`. it is both
  # the CIFS credentials file on the clients and the EnvironmentFile that seeds
  # smbpasswd on bellona.
  "bellona-smb.age" = {
    publicKeys = keys.home-devices ++ [ keys.bellona-user ];
  };
  # slskd Soulseek credentials (SLSKD_SOULSEEK_USERNAME/PASSWORD).
  "slskd-env.age" = {
    publicKeys = keys.home-devices ++ [ keys.bellona-user ];
  };
  "grafana-admin.age" = {
    publicKeys = keys.home-devices ++ [ keys.bellona-user ];
  };
  "homelab-api-token.age" = {
    publicKeys = keys.home-devices ++ [ keys.bellona-user ];
  };
  # Home Assistant long-lived token for homelab-api's presence lookup.
  "ha-token.age" = {
    publicKeys = keys.home-devices ++ [ keys.bellona-user ];
  };
  # Real-Debrid WebDAV credentials: `username=` + `password=` lines, where the
  # password is the account's WebDAV password (account settings), not the API
  # token. consumed by the rclone mount in nixos/bellona/debrid.nix.
  "real-debrid-webdav.age" = {
    publicKeys = keys.home-devices ++ [ keys.bellona-user ];
  };
  # authelia's OIDC provider: the JWT signing hmac and the issuer private key
  # (the module templates the key into a jwks entry, so it stays out of the
  # store). bellona only.
  "authelia-oidc-hmac.age" = {
    publicKeys = [ keys.bellona-user ];
  };
  "authelia-oidc-issuer.age" = {
    publicKeys = [ keys.bellona-user ];
  };
  # plaintext OIDC client secret for jellyfin's SSO plugin. the pbkdf2 digest in
  # ingress.nix is derived from this value.
  "jellyfin-oidc-client.age" = {
    publicKeys = [ keys.bellona-user ];
  };
  # jellyfin's local admin password. the startup-wizard oneshot in
  # nixos/bellona/debrid.nix renames the first user jellyfin creates at boot and
  # sets this, so the box has a way in when authelia is down.
  "jellyfin-admin.age" = {
    publicKeys = keys.home-devices ++ [ keys.bellona-user ];
  };
  "restic-password.age" = {
    publicKeys = keys.home-devices ++ [ keys.bellona-user ];
  };

  # house wireguard (fleet/wireguard.nix, nixos/bellona/wireguard.nix). the
  # public halves live in the repo; these are the private halves. the server key
  # also goes to home-devices so luna can decrypt it to verify the peer config.
  "wg-server.age" = {
    publicKeys = keys.home-devices ++ [ keys.bellona-user ];
  };
  "wg-luna.age" = {
    publicKeys = keys.home-devices;
  };
  "wg-hermes.age" = {
    publicKeys = keys.home-devices;
  };
  "wg-iris.age" = {
    publicKeys = keys.home-devices;
  };
  "wg-android.age" = {
    publicKeys = keys.home-devices;
  };
}
