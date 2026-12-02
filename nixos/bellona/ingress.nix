# ingress: one Caddy on the LAN address, one Authelia instance, wildcard cert
# via Cloudflare DNS-01. services bind loopback; only 443 is public.
#
# tailscale serve already owns :443 on the tailscale0 address, so Caddy binds
# the LAN address explicitly. tailnet clients reach services by the public DNS
# name (or split DNS on the LAN).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.me.bellona;
  domain = cfg.domain;
  authUrl = "https://auth.${domain}";
  autheliaPort = 9091;
  certName = domain;

  forwardAuth = ''
    # a client can send its own Remote-User; strip it before authelia answers so
    # only the copy_headers value below ever reaches the upstream. caddy's
    # copy_headers would overwrite it anyway -- this keeps the "trusted header"
    # promise honest even if a bypassed vhost is ever handed the same block.
    request_header -Remote-User
    forward_auth 127.0.0.1:${toString autheliaPort} {
      uri /api/authz/forward-auth
      copy_headers Remote-User Remote-Groups Remote-Name Remote-Email
      # jellyfin (and grafana) send their own Authorization header. authelia
      # tries to parse it, does not know the "MediaBrowser" scheme, and answers
      # 401 with a Basic challenge -- which the browser renders as a password
      # dialog. the header is for the upstream only: drop it from the auth
      # subrequest.
      header_up -Authorization
    }
  '';

  vhost =
    {
      upstream,
      protect ? true,
      extra ? "",
    }:
    {
      useACMEHost = certName;
      listenAddresses = [ cfg.lanAddress ];
      extraConfig =
        extra
        + lib.optionalString protect forwardAuth
        + ''
          reverse_proxy ${upstream}
        '';
    };

  # the registry is the single source: every published app gets a vhost, an
  # authelia rule and a dashboard widget from the same attr, so a new service
  # cannot end up reachable-but-unlisted or listed-but-unreachable.
  published = lib.filter (a: a.publish && a.subdomain != null) (lib.attrValues cfg.apps);
  domainOf = a: "${a.subdomain}.${domain}";
  protectedDomains = map domainOf (lib.filter (a: a.protect) published);
  bypassDomains = map domainOf (lib.filter (a: !a.protect) published);
in
{
  config = lib.mkIf cfg.enable {
    age.secrets.authelia-jwt = {
      file = ../../secrets/authelia-jwt.age;
      owner = "authelia-main";
      mode = "0400";
    };
    age.secrets.authelia-storage-key = {
      file = ../../secrets/authelia-storage-key.age;
      owner = "authelia-main";
      mode = "0400";
    };
    age.secrets.authelia-session-secret = {
      file = ../../secrets/authelia-session-secret.age;
      owner = "authelia-main";
      mode = "0400";
    };
    age.secrets.cloudflare-dns-token.file = ../../secrets/cloudflare-dns-token.age;
    age.secrets.authelia-oidc-hmac = {
      file = ../../secrets/authelia-oidc-hmac.age;
      owner = "authelia-main";
      mode = "0400";
    };
    age.secrets.authelia-oidc-issuer = {
      file = ../../secrets/authelia-oidc-issuer.age;
      owner = "authelia-main";
      mode = "0400";
    };

    networking.firewall.allowedTCPPorts = [ 443 ];

    # ssh is LAN + tailnet only. the router forwards just 443, so this is
    # belt-and-braces: if another port is ever forwarded, ssh still refuses
    # strangers. nixpkgs' iptables backend has no extraInputRules (that option
    # is nftables-only), and extraCommands runs AFTER the per-port accepts, so
    # insert at the head of nixos-fw instead. `-w` takes the xtables lock the
    # firewall script also holds; `nixos-fw-refuse` sends a reset so clients
    # fail fast instead of hanging on a drop.
    networking.firewall.extraCommands = ''
      iptables -w -I nixos-fw 1 -p tcp --dport 22 -s 192.168.2.0/24 -j nixos-fw-accept
      iptables -w -I nixos-fw 2 -p tcp --dport 22 -s 100.64.0.0/10 -j nixos-fw-accept
      iptables -w -I nixos-fw 3 -p tcp --dport 22 -s 127.0.0.0/8 -j nixos-fw-accept
      # the wireguard tunnel. traffic that stays on this box is not NATed, so it
      # arrives with a 10.13.13.x source and would otherwise hit the refuse
      # below -- which is what made ssh over the tunnel time out.
      iptables -w -I nixos-fw 4 -p tcp --dport 22 -s 10.13.13.0/24 -j nixos-fw-accept
      iptables -w -I nixos-fw 5 -p tcp --dport 22 -j nixos-fw-refuse
      ip6tables -w -I nixos-fw 1 -p tcp --dport 22 -s fd7a:115c:a1e0::/48 -j nixos-fw-accept
      ip6tables -w -I nixos-fw 2 -p tcp --dport 22 -s fe80::/10 -j nixos-fw-accept
      ip6tables -w -I nixos-fw 3 -p tcp --dport 22 -s ::1/128 -j nixos-fw-accept
      ip6tables -w -I nixos-fw 4 -p tcp --dport 22 -j nixos-fw-refuse
    '';

    security.acme = {
      acceptTerms = true;
      defaults.email = "arilotter@gmail.com";
      certs.${certName} = {
        domain = "*.${domain}";
        extraDomainNames = [ domain ];
        dnsProvider = "cloudflare";
        environmentFile = config.age.secrets.cloudflare-dns-token.path;
        group = "caddy";
        reloadServices = [ "caddy.service" ];
      };
    };

    services.caddy = {
      enable = true;
      virtualHosts = {
        "auth.${domain}" = {
          useACMEHost = certName;
          listenAddresses = [ cfg.lanAddress ];
          extraConfig = ''
            reverse_proxy 127.0.0.1:${toString autheliaPort}
          '';
        };
      }
      // lib.listToAttrs (
        map (a: {
          name = "${a.subdomain}.${domain}";
          value = vhost {
            # registry apps default to loopback; the sparks collector carries
            # its own host because it runs on phobos.
            upstream = "${a.host}:${toString a.port}";
            protect = a.protect;
          };
        }) published
      );
    };

    services.authelia.instances.main = {
      enable = true;
      secrets = {
        jwtSecretFile = config.age.secrets.authelia-jwt.path;
        storageEncryptionKeyFile = config.age.secrets.authelia-storage-key.path;
        sessionSecretFile = config.age.secrets.authelia-session-secret.path;
        # OIDC provider: the hmac signs JWTs, the issuer key is injected by the
        # module as a jwks entry (it templates CREDENTIALS_DIRECTORY into the
        # config, so the private key never lands in the store).
        oidcHmacSecretFile = config.age.secrets.authelia-oidc-hmac.path;
        oidcIssuerPrivateKeyFile = config.age.secrets.authelia-oidc-issuer.path;
      };
      settings = {
        theme = "dark";
        server.address = "tcp://127.0.0.1:${toString autheliaPort}";
        log.level = "info";
        # brute-force brake on the only internet-facing login. mode ip, not
        # user: a user ban lets an attacker lock ethie out of her own portal by
        # failing three times on her name. the ip is what actually has to pay.
        regulation = {
          modes = [ "ip" ];
          max_retries = 3;
          find_time = "2m";
          ban_time = "15m";
        };
        totp.issuer = domain;
        authentication_backend.file.path = "/etc/authelia/users.yml";
        # named networks so the access rules can be scoped by where the request
        # came from. authelia matches these against the first X-Forwarded-For
        # hop, which caddy sets to the real peer and does not accept from
        # clients, so they cannot be spoofed.
        definitions.network = {
          home = [ "192.168.2.0/24" ];
          tunnel = [ "10.13.13.0/24" ];
        };
        access_control = {
          default_policy = "deny";
          rules = [
            # the portal is the one thing that must answer without a session,
            # or you can never log in.
            {
              domain = "auth.${domain}";
              policy = "bypass";
            }
          ]
          ++ lib.optionals (protectedDomains != [ ]) [
            {
              # grafana has no login form and reads Remote-User from the
              # forward-auth response. a bypass rule answers 200 without that
              # header, so grafana stays one_factor from the house and the
              # tunnel: no TOTP, but a real session behind the header.
              domain = "grafana.${domain}";
              networks = [
                "home"
                "tunnel"
              ];
              policy = "one_factor";
            }
            {
              # everything else from a known machine is auto-authed: no prompt
              # at all. the gate is the wifi password or a wireguard key.
              domain = protectedDomains;
              networks = [
                "home"
                "tunnel"
              ];
              policy = "bypass";
            }
            {
              # the public plane keeps two_factor, with no per-path carve-outs.
              domain = protectedDomains;
              policy = "two_factor";
            }
          ]
          ++ lib.optional (bypassDomains != [ ]) {
            # apps that carry their own auth (immich's OIDC and share links)
            # skip forward-auth entirely and gate themselves.
            domain = bypassDomains;
            policy = "bypass";
          };
        };
        # OIDC clients. two apps need a real identity of their own (jellyfin's
        # per-user watch state, hermes' session), and both are public clients
        # using PKCE -- no shared secret to keep in agenix.
        #
        # jellyfin: 9p4/jellyfin-plugin-sso was archived in May 2026; the
        # maintained fork is be-nj/jellyfin-sso (jellyfin 12, authelia support).
        # its redirect uri carries a plugin-generated provider id, so the exact
        # path is only known after the plugin is installed -- check the provider
        # card and adjust redirect_uris then.
        identity_providers.oidc.clients = [
          {
            client_id = "jellyfin";
            client_name = "Jellyfin";
            public = true;
            require_pkce = true;
            pkce_challenge_method = "S256";
            redirect_uris = [ "https://media.${domain}/sso/oidc/callback/jellyfin" ];
            scopes = [
              "openid"
              "profile"
              "email"
              "groups"
              "offline_access"
            ];
            audience = [ "jellyfin" ];
            grant_types = [
              "authorization_code"
              "refresh_token"
            ];
            response_types = [ "code" ];
            token_endpoint_auth_method = "none";
            authorization_policy = "two_factor";
            consent_mode = "implicit";
          }
          {
            # immich's oauth config is seeded from immich-config.json
            # (apps.nix) rather than the admin UI. photos.packet.dog bypasses
            # forward-auth -- immich's own OIDC login IS the gate there, with
            # autoLaunch dropping straight into the portal.
            client_id = "immich";
            client_name = "Immich";
            public = true;
            require_pkce = true;
            pkce_challenge_method = "S256";
            redirect_uris = [
              "https://photos.${domain}/auth/login"
              "https://photos.${domain}/user-settings"
              "https://photos.${domain}/api/oauth/mobile-redirect"
            ];
            scopes = [
              "openid"
              "profile"
              "email"
              "groups"
              "offline_access"
            ];
            audience = [ "immich" ];
            grant_types = [
              "authorization_code"
              "refresh_token"
            ];
            response_types = [ "code" ];
            token_endpoint_auth_method = "none";
            authorization_policy = "two_factor";
            consent_mode = "implicit";
          }
          {
            # hermes ships a generic self-hosted OIDC dashboard provider
            # (plugins/dashboard_auth/self_hosted), so the webapp's password form
            # becomes a "sign in with authelia" button. redirect is the provider's
            # fixed /auth/callback under dashboard.public_url.
            client_id = "hermes";
            client_name = "Hermes";
            public = true;
            require_pkce = true;
            pkce_challenge_method = "S256";
            redirect_uris = [ "https://hermes.${domain}/auth/callback" ];
            scopes = [
              "openid"
              "profile"
              "email"
              "groups"
              "offline_access"
            ];
            audience = [ "hermes" ];
            grant_types = [
              "authorization_code"
              "refresh_token"
            ];
            response_types = [ "code" ];
            token_endpoint_auth_method = "none";
            authorization_policy = "two_factor";
            consent_mode = "implicit";
          }
        ];
        session = {
          name = "authelia_session";
          same_site = "lax";
          expiration = "12h";
          inactivity = "1h";
          cookies = [
            {
              domain = domain;
              authelia_url = authUrl;
              default_redirection_url = "https://home.${domain}";
            }
          ];
        };
        storage.local.path = "/var/lib/authelia-main/db.sqlite3";
        notifier.filesystem.filename = "/var/lib/authelia-main/notification.txt";
      };
    };

    # file backend users. the hash is argon2id; rotate with
    # `nix run nixpkgs#authelia -- crypto hash generate argon2 --password '...'`
    environment.etc."authelia/users.yml".text = ''
      users:
        ethie:
          displayname: ethie
          password: "$argon2id$v=19$m=65536,t=3,p=4$oaACm/iPV/GMY9ehonkpvw$MNTaruvqCc2njs7jYkTlSw4z90bPAox644QQM0PsfmY"
          email: arilotter@gmail.com
          groups:
            - admins
    '';
    # ACME only ever creates the _acme-challenge TXT records. A records are
    # routing, not proof of ownership, so Caddy never touches them. this
    # upserts @ and * to the current public IP; it needs Zone.DNS Edit plus
    # Zone.Zone Read on the token.
    systemd.services.bellona-ddns = {
      description = "upsert packet.dog A records from the current public IP";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        EnvironmentFile = config.age.secrets.cloudflare-dns-token.path;
      };
      script = ''
        set -euo pipefail
        ip=$(${pkgs.curl}/bin/curl -fsS https://cloudflare.com/cdn-cgi/trace | ${pkgs.gnused}/bin/sed -n 's/^ip=//p')
        [ -n "$ip" ] || exit 1
        zone=$(${pkgs.curl}/bin/curl -fsS -H "Authorization: Bearer $CLOUDFLARE_DNS_API_TOKEN" "https://api.cloudflare.com/client/v4/zones?name=${cfg.domain}" | ${pkgs.jq}/bin/jq -r '.result[0].id // empty')
        [ -n "$zone" ] || exit 1
        for name in "${cfg.domain}" "*.${cfg.domain}"; do
          payload=$(${pkgs.jq}/bin/jq -nc --arg n "$name" --arg ip "$ip" '{type:"A",name:$n,content:$ip,ttl:120,proxied:false}')
          id=$(${pkgs.curl}/bin/curl -fsS -H "Authorization: Bearer $CLOUDFLARE_DNS_API_TOKEN" "https://api.cloudflare.com/client/v4/zones/$zone/dns_records?type=A&name=$name" | ${pkgs.jq}/bin/jq -r '.result[0].id // empty')
          if [ -n "$id" ]; then
            ${pkgs.curl}/bin/curl -fsS -X PUT -H "Authorization: Bearer $CLOUDFLARE_DNS_API_TOKEN" -H "Content-Type: application/json" --data "$payload" "https://api.cloudflare.com/client/v4/zones/$zone/dns_records/$id" >/dev/null
          else
            ${pkgs.curl}/bin/curl -fsS -X POST -H "Authorization: Bearer $CLOUDFLARE_DNS_API_TOKEN" -H "Content-Type: application/json" --data "$payload" "https://api.cloudflare.com/client/v4/zones/$zone/dns_records" >/dev/null
          fi
        done
      '';
    };
    systemd.timers.bellona-ddns = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitInactiveSec = "5min";
        Persistent = true;
      };
    };
  };
}
