# apps: photos, music, seedbox, home automation, dashboard, knowledge vault.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.me.bellona;

  # immich's supported declarative mode: IMMICH_CONFIG_FILE replaces the
  # database-backed system config wholesale, and the UI stops being writable.
  # that is the point -- the file is the source of truth. keys left out fall
  # back to immich's defaults.
  immichConfig = pkgs.writeText "immich-config.json" (
    builtins.toJSON {
      oauth = {
        enabled = true;
        issuerUrl = "https://auth.${cfg.domain}";
        clientId = "immich";
        clientSecret = "";
        scope = "openid profile email";
        signingAlgorithm = "RS256";
        buttonText = "Sign in with Authelia";
        autoRegister = true;
        autoLaunch = true;
        mobileOverrideEnabled = true;
        mobileRedirectUri = "https://photos.${cfg.domain}/api/oauth/mobile-redirect";
      };
    }
  );
  beetsConfig = pkgs.writeText "beets-config.yaml" ''
    directory: /tank/music/library
    library: /var/lib/beets/library.db
    import:
      move: yes
      write: yes
      quiet: yes
      autotag: yes
    paths:
      default: $albumartist/$album%aunique{}/$track $title
  '';

  # ── dashboard generation ────────────────────────────────────────────────
  # everything below is derived from me.bellona.apps (registry.nix), so a new
  # service shows up on the dashboard with status, uptime and a link without
  # anyone editing this file.
  apps = cfg.apps;
  published = lib.filterAttrs (_: a: a.publish && a.subdomain != null) apps;
  apiBase = "http://127.0.0.1:8091";

  # the same table homelab-api reads at runtime. it lives in the store, so it
  # changes only when the registry does, which is exactly when the unit restarts.
  registryJson = pkgs.writeText "homelab-apps.json" (
    builtins.toJSON {
      domain = cfg.domain;
      apps = lib.mapAttrs (_: a: {
        inherit (a)
          title
          port
          host
          subdomain
          unit
          healthPath
          flavor
          note
          ;
      }) apps;
    }
  );

  appTemplate = ''
    <div class="flex justify-between" data-hl="app-{{ .JSON.String "slug" }}">
      <a class="size-h4 color-highlight" href="{{ .JSON.String "url" }}">{{ .JSON.String "title" }}</a>
      <span class="size-h6 {{ if .JSON.Bool "up" }}color-positive{{ else }}color-negative{{ end }}">{{ .JSON.String "status" }}</span>
    </div>
    <ul class="list-horizontal-text margin-top-10">
      <li>uptime {{ .JSON.String "uptime_7d" }}</li>
      <li>{{ .JSON.Int "restarts_30d" }} restarts</li>
      <li>{{ .JSON.Int "latency_ms" }}ms</li>
    </ul>
    <p class="size-h6 color-paragraph margin-top-10">{{ .JSON.String "info" }}</p>
    <p class="size-h6 margin-top-10"><a href="/{{ .JSON.String "slug" }}">status page</a></p>
  '';

  # the per-app tab. same backend, more of it: both uptime windows, restarts,
  # latency, the unit and the http code behind the probe.
  appDetailTemplate = ''
    <div class="flex justify-between" data-hl="app-{{ .JSON.String "slug" }}">
      <span class="size-h3 color-highlight">{{ .JSON.String "title" }}</span>
      <span class="size-h3 {{ if .JSON.Bool "up" }}color-positive{{ else }}color-negative{{ end }}">{{ .JSON.String "status" }}</span>
    </div>
    <ul class="list-horizontal-text margin-top-10">
      <li><a href="{{ .JSON.String "url" }}">{{ .JSON.String "url" }}</a></li>
      <li>unit {{ .JSON.String "unit" }}</li>
      <li>http {{ .JSON.String "code" }}</li>
    </ul>
    <div class="flex justify-between text-center margin-top-15">
      <div>
        <div class="size-h3 color-highlight">{{ .JSON.String "uptime_24h" }}</div>
        <div class="size-h6">24H</div>
      </div>
      <div>
        <div class="size-h3 color-highlight">{{ .JSON.String "uptime_7d" }}</div>
        <div class="size-h6">7D</div>
      </div>
      <div>
        <div class="size-h3 color-highlight">{{ .JSON.String "uptime_30d" }}</div>
        <div class="size-h6">30D</div>
      </div>
      <div>
        <div class="size-h3 color-highlight">{{ .JSON.Int "restarts_30d" }}</div>
        <div class="size-h6">RESTARTS</div>
      </div>
      <div>
        <div class="size-h3 color-highlight">{{ .JSON.Int "latency_ms" }}ms</div>
        <div class="size-h6">LATENCY</div>
      </div>
    </div>
    <p class="size-h4 color-paragraph margin-top-15">{{ .JSON.String "info" }}</p>
  '';

  machineTemplate = ''
    <div class="flex justify-between text-center" data-hl="machine">
      <div>
        <div class="size-h3 color-highlight">{{ .JSON.Float "cpu_pct" | printf "%.0f" }}%</div>
        <div class="size-h6">CPU</div>
      </div>
      <div>
        <div class="size-h3 color-highlight">{{ .JSON.Float "mem_pct" | printf "%.0f" }}%</div>
        <div class="size-h6">RAM</div>
      </div>
      <div>
        <div class="size-h3 color-highlight">{{ .JSON.Float "gpu_pct" | printf "%.0f" }}%</div>
        <div class="size-h6">iGPU</div>
      </div>
    </div>
    <ul class="list-horizontal-text margin-top-15">
      <li>{{ .JSON.String "mem_used" }} / {{ .JSON.String "mem_total" }}</li>
      <li>load {{ .JSON.String "load" }}</li>
      <li>gpu {{ .JSON.String "gpu_temp" }}</li>
    </ul>
    <ul class="list-horizontal-text margin-top-10">
      {{ range .JSON.Array "temps" }}<li>{{ .String "label" }} {{ .Float "c" | printf "%.0f" }}C</li>{{ end }}
    </ul>
    <ul class="list-horizontal-text margin-top-10">
      {{ range .JSON.Array "disks" }}<li>{{ .String "label" }} {{ .String "pct" }}%</li>{{ end }}
    </ul>
    {{ range .JSON.Array "zfs" }}
    <div class="size-h6 margin-top-10">{{ .String "name" }}: {{ .String "alloc" }} / {{ .String "size" }} ({{ .String "health" }})</div>
    {{ end }}
  '';

  sparksTemplate = ''
    <div data-hl="sparks">
    <div class="flex justify-between">
      <span class="size-h4 color-highlight">{{ .JSON.String "model" }}</span>
      <span class="size-h6 {{ if .JSON.Bool "up" }}color-positive{{ else }}color-negative{{ end }}">{{ .JSON.String "state" }}</span>
    </div>
    <ul class="list-horizontal-text margin-top-10">
      <li>{{ .JSON.String "spec" }}</li>
    </ul>
    <div class="size-h6 color-highlight margin-top-10">{{ .JSON.String "live" }}</div>
    <ul class="list-horizontal-text margin-top-10">
      <li>{{ .JSON.String "engine" }}</li>
      <li>{{ .JSON.String "pair" }}</li>
    </ul>
    {{ range .JSON.Array "nodes" }}
    <div class="flex justify-between margin-top-10">
      <span class="size-h6 color-highlight">{{ .String "host" }}</span>
      <span class="size-h6">{{ .String "line" }}</span>
    </div>
    {{ end }}
    {{ range .JSON.Array "activity" }}
    <p class="size-h6 color-paragraph">{{ .String "line" }}</p>
    {{ end }}
    <p class="size-h6 margin-top-10"><a href="/sparks">live view →</a></p>
    </div>
  '';

  presenceTemplate = ''
    <div data-hl="presence">
    {{ if .JSON.Array "people" }}
    <ul class="list list-gap-10">
      {{ range .JSON.Array "people" }}
      <li class="flex justify-between">
        <span class="size-h4 color-highlight">{{ .String "name" }}</span>
        <span class="size-h6">{{ .String "state" }}</span>
      </li>
      {{ end }}
    </ul>
    {{ else }}
    <p class="size-h6 color-paragraph">no presence data</p>
    {{ end }}
    </div>
  '';

  torrentsTemplate = ''
    <div class="flex justify-between" data-hl="seedbox">
      <span class="size-h4 color-highlight">{{ .JSON.String "up" }} up</span>
      <span class="size-h4 color-highlight">{{ .JSON.String "down" }} down</span>
    </div>
    <ul class="list-horizontal-text margin-top-10">
      <li>ratio {{ .JSON.Float "ratio" | printf "%.2f" }}</li>
      <li>{{ .JSON.Int "count" }} torrents</li>
    </ul>
  '';

  appWidget = slug: a: {
    type = "custom-api";
    title = a.title;
    # the card body already carries the title, so no widget header.
    hide-header = true;
    # the page content is re-fetched client-side every 15s; a 10s server cache
    # keeps the probe fresh without hammering ten listeners on every tick.
    cache = "10s";
    url = "${apiBase}/app/${slug}";
    template = appTemplate;
  };

  appPage = slug: a: {
    name = a.title;
    slug = slug;
    columns = [
      {
        size = "full";
        widgets = [
          {
            type = "custom-api";
            title = a.title;
            hide-header = true;
            cache = "10s";
            url = "${apiBase}/app/${slug}";
            template = appDetailTemplate;
          }
        ];
      }
    ];
  };

  # media, then home, then infra -- so the wall and the tab order follow the
  # group instead of the attr name.
  orderedSlugs = lib.concatMap (g: lib.attrNames (lib.filterAttrs (_: a: a.group == g) published)) [
    "media"
    "home"
    "infra"
  ];
  # the sparks collector is a telemetry source, not a service: it keeps its
  # summary widget on the home page and gets the live view page instead of a
  # status card and a wall tile.
  statusSlugs = lib.filter (s: s != "sparks") orderedSlugs;
  # split-column tiles the cards two-wide on desktop and collapses to a single
  # column on mobile, which is the layout glance supports natively.
  wall = {
    type = "split-column";
    max-columns = 2;
    widgets = map (s: appWidget s published.${s}) statusSlugs;
  };
  appPages = map (s: appPage s published.${s}) statusSlugs;
  # the collector serves its own page and streams over SSE, so this is a real
  # iframe rather than glance's extension widget (which fetches the body once,
  # server-side, and would freeze the view at one snapshot). the summary widget
  # below it is what keeps the page's 15s swap from replacing the whole page --
  # an unmarked page takes the full-body fallback and would reload the iframe.
  sparksPage = lib.optionals (published ? sparks) [
    {
      name = published.sparks.title;
      slug = "sparks";
      columns = [
        {
          size = "full";
          widgets = [
            {
              type = "iframe";
              title = "sparks";
              source = "https://${published.sparks.subdomain}.${cfg.domain}/";
              height = 780;
            }
            {
              type = "custom-api";
              title = "engine";
              cache = "5s";
              url = "${apiBase}/sparks";
              template = sparksTemplate;
            }
          ];
        }
      ];
    }
  ];
in
{
  config = lib.mkIf cfg.enable {
    age.secrets.slskd-env.file = ../../secrets/slskd-env.age;
    age.secrets.homelab-api-token.file = ../../secrets/homelab-api-token.age;
    age.secrets.ha-token.file = ../../secrets/ha-token.age;

    # ── photos ────────────────────────────────────────────────────────────
    services.immich = {
      enable = true;
      host = "127.0.0.1";
      port = 2283;
      mediaLocation = "/tank/photos";
      # strix halo ROCm is uneven; start on CPU and measure before enabling
      # accelerationDevices = [ "/dev/dri/renderD128" ];
    };
    # the config file replaces the db-backed system config; see immichConfig.
    systemd.services.immich-server.environment.IMMICH_CONFIG_FILE = "${immichConfig}";
    systemd.services.immich-server.after = [ "zfs-mount.service" ];
    systemd.services.immich-server.requires = [ "zfs-mount.service" ];
    systemd.services.immich-machine-learning.after = [ "zfs-mount.service" ];
    systemd.services.immich-machine-learning.requires = [ "zfs-mount.service" ];

    # ── music ─────────────────────────────────────────────────────────────
    services.navidrome = {
      enable = true;
      user = "navidrome";
      group = "media";
      settings = {
        Address = "127.0.0.1";
        Port = 4533;
        MusicFolder = "/tank/music/library";
        ScanSchedule = "@every 1h";
        # the portal is the login: caddy copies authelia's Remote-User onto the
        # upstream request and navidrome only believes it from loopback. first
        # header-authenticated user becomes admin; later ones are created with
        # random passwords, so user editing stays on for Subsonic clients, which
        # hit the LAN address directly and fall back to a navidrome password
        # (source is not 127.0.0.1, so the header path is not taken).
        ExtAuth = {
          TrustedSources = "127.0.0.1/32";
          UserHeader = "Remote-User";
        };
      };
    };
    systemd.services.navidrome.after = [ "zfs-mount.service" ];
    systemd.services.navidrome.requires = [ "zfs-mount.service" ];

    services.slskd = {
      enable = true;
      user = "slskd";
      group = "media";
      environmentFile = config.age.secrets.slskd-env.path;
      settings = {
        web = {
          ip_address = "127.0.0.1";
          port = 5030;
          authentication.disabled = true; # behind Caddy forward-auth
        };
        directories = {
          downloads = "/tank/music/inbox";
          incomplete = "/tank/music/inbox/.incomplete";
        };
        shares.directories = [ "/tank/music/library" ];
        soulseek.listen_port = 50300;
      };
    };
    systemd.services.slskd.after = [ "zfs-mount.service" ];
    systemd.services.slskd.requires = [ "zfs-mount.service" ];
    # slskd validates its directories on startup and refuses to run if the
    # incomplete dir is missing -- it does not create it itself. the service
    # user already has group write on /tank/music/inbox, so create it in the
    # same sandbox rather than as root.
    systemd.services.slskd.preStart = ''
      ${pkgs.coreutils}/bin/mkdir -p /tank/music/inbox/.incomplete
    '';
    networking.firewall.allowedTCPPorts = [
      50300
      8091
    ];

    systemd.services.beets-import = {
      description = "import slskd downloads into the beets library";
      after = [
        "network.target"
        "zfs-mount.service"
      ];
      requires = [ "zfs-mount.service" ];
      serviceConfig = {
        Type = "oneshot";
        User = "ethernet";
        Group = "users";
      };
      script = ''
        ${pkgs.beets}/bin/beet -c ${beetsConfig} import -q /tank/music/inbox
      '';
    };
    systemd.timers.beets-import = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "hourly";
        Persistent = true;
      };
    };

    # ── home automation ───────────────────────────────────────────────────
    services.mosquitto = {
      enable = true;
      listeners = [
        {
          port = 1883;
          address = "127.0.0.1";
          settings.allow_anonymous = true;
        }
      ];
    };

    services.home-assistant = {
      enable = true;
      configWritable = false;
      config = {
        homeassistant = {
          name = "bellona";
          latitude = 43.6532;
          longitude = -79.3832;
          unit_system = "metric";
          time_zone = "America/Toronto";
        };
        http.server_host = [ "127.0.0.1" ];
        http.server_port = 8123;
        # every request arrives from caddy on 127.0.0.1, so HA's trusted_networks
        # provider authenticates it as the owner and never renders a login form --
        # authelia's forward-auth is the only gate on the public path. the
        # homeassistant provider stays listed so a direct LAN/tailnet hit can
        # still log in normally. allow_bypass_login needs exactly one user;
        # with several HA shows a picker instead of a password.
        auth_providers = [
          { type = "homeassistant"; }
          {
            type = "trusted_networks";
            trusted_networks = [ "127.0.0.1" ];
            allow_bypass_login = true;
          }
        ];
        # full-resolution history forever. long-term statistics are already
        # kept forever by HA; this keeps every state change too.
        recorder = {
          db_url = "sqlite:////var/lib/hass/home-assistant_v2.db";
          purge_keep_days = 3650;
          auto_purge = false;
        };
      };
    };

    services.zigbee2mqtt = lib.mkIf cfg.zigbee.enable {
      enable = true;
      settings = {
        mqtt.server = "mqtt://127.0.0.1:1883";
        serial = {
          port = "/dev/ttyACM0";
          adapter = "zstack";
        };
        frontend = {
          host = "127.0.0.1";
          port = 8092;
        };
      };
    };

    # ── dashboard ─────────────────────────────────────────────────────────
    # one scrollable page: machine, sparks, presence, seedbox, the service wall
    # and the bookmarks, then a tab per app with its own status detail. all of
    # it is generated from me.bellona.apps, so adding an app adds both its card
    # and its tab.
    services.glance = {
      enable = true;
      settings = {
        server = {
          host = "127.0.0.1";
          port = 8090;
        };
        # glance has no client-side refresh of its own, so widget bodies are
        # re-fetched every 15s and swapped in place. only the .widget-content of
        # each marked widget is replaced -- swapping #page-content wholesale
        # drops glance's masonry columns and the 2-wide tiling with them.
        document.head = ''
          <script>
            (function () {
              var every = 15000;
              function slug() {
                var parts = window.location.pathname.replace(/\/+$/, "").split("/").filter(Boolean);
                return parts.length ? parts[parts.length - 1] : "home";
              }
              function swap(html) {
                var cur = document.getElementById("page-content");
                if (!cur) return;
                var fresh = new DOMParser().parseFromString(html, "text/html");
                var marks = cur.querySelectorAll("[data-hl]");
                var swapped = 0;
                for (var i = 0; i < marks.length; i++) {
                  var key = marks[i].getAttribute("data-hl");
                  var src = fresh.querySelector('[data-hl="' + key + '"]');
                  if (!src) continue;
                  var dstBox = marks[i].closest(".widget-content");
                  var srcBox = src.closest(".widget-content");
                  if (!dstBox || !srcBox) continue;
                  dstBox.innerHTML = srcBox.innerHTML;
                  swapped++;
                }
                // nothing matched means the config changed under us; take it whole
                if (swapped === 0) cur.innerHTML = html;
              }
              var busy = false;
              function refresh() {
                if (busy || document.hidden) return;
                busy = true;
                fetch("/api/pages/" + slug() + "/content/", { cache: "no-store" })
                  .then(function (r) { return r.ok ? r.text() : null; })
                  .then(function (html) {
                    if (html !== null) swap(html);
                  })
                  .catch(function () {})
                  .then(function () { busy = false; });
              }
              document.addEventListener("visibilitychange", function () {
                if (!document.hidden) refresh();
              });
              setInterval(refresh, every);
            })();
          </script>
        '';
        pages = [
          {
            name = "home";
            columns = [
              {
                size = "small";
                widgets = [
                  {
                    type = "custom-api";
                    title = "bellona";
                    cache = "5s";
                    url = "${apiBase}/machine";
                    template = machineTemplate;
                  }
                  {
                    type = "custom-api";
                    title = "sparks";
                    cache = "5s";
                    url = "${apiBase}/sparks";
                    template = sparksTemplate;
                  }
                  {
                    type = "custom-api";
                    title = "presence";
                    cache = "60s";
                    url = "${apiBase}/presence";
                    template = presenceTemplate;
                  }
                  {
                    type = "custom-api";
                    title = "seedbox";
                    cache = "5s";
                    url = "${apiBase}/torrents";
                    template = torrentsTemplate;
                  }
                ];
              }
              {
                size = "full";
                widgets = [ wall ];
              }
              {
                size = "small";
                widgets = [
                  {
                    type = "bookmarks";
                    groups = [
                      {
                        # glance 0.8 keys these as `title`, not `name` -- `name`
                        # parses fine and then renders as an empty row.
                        title = "services";
                        links = lib.mapAttrsToList (_: a: {
                          title = a.title;
                          url = "https://${a.subdomain}.${cfg.domain}";
                        }) published;
                      }
                    ];
                  }
                ];
              }
            ];
          }
        ]
        ++ appPages
        ++ sparksPage;
      };
    };

    systemd.services.homelab-api = {
      description = "homelab summary API";
      wantedBy = [ "multi-user.target" ];
      after = [
        "network.target"
        "victoriametrics.service"
        "home-assistant.service"
      ];
      serviceConfig = {
        # the app registry is passed in as JSON so the unit knows which apps to
        # report on without a second hand-kept list.
        ExecStart = "${pkgs.python3}/bin/python3 ${./homelab-api.py} ${registryJson}";
        Restart = "on-failure";
      };
    };
    systemd.services.qbt-exporter = {
      description = "qBittorrent prometheus exporter";
      wantedBy = [ "multi-user.target" ];
      after = [ "network.target" ];
      serviceConfig = {
        ExecStart = "${pkgs.python3}/bin/python3 ${./qbt-exporter.py}";
        Restart = "on-failure";
      };
    };

    # ── knowledge vault ───────────────────────────────────────────────────
    services.syncthing = {
      enable = true;
      user = "ethernet";
      dataDir = "/home/ethernet/.local/state/syncthing";
      configDir = "/home/ethernet/.config/syncthing";
      settings = {
        gui.address = "127.0.0.1:8384";
        folders.vault = {
          id = "vault";
          label = "vault";
          path = "/tank/vault";
        };
      };
    };
    systemd.services.syncthing.after = [ "zfs-mount.service" ];
    systemd.services.syncthing.requires = [ "zfs-mount.service" ];

    # ── Hermes session archive ────────────────────────────────────────────
    # "every trace" = every Hermes home. phobos/deimos do not run Hermes, so
    # the sources are the boxes that do. hardlink snapshots keep daily copies
    # cheap on ZFS; nothing is ever deleted.
    systemd.services.hermes-archive = {
      description = "snapshot Hermes homes to tank/traces";
      after = [
        "network.target"
        "zfs-mount.service"
      ];
      requires = [ "zfs-mount.service" ];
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
  };
}
