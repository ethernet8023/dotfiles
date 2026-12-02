# Fleet networking: one inventory, one name, three planes

How the boxes address each other, how `packet.dog` resolves, how authelia treats
requests from the house and the tailnet, and how the shares get mounted. Written
after probing the fleet on 2026-12-01; treat the numbers as evidence with a shelf
life, re-probe with `just net-check` before trusting them.

The shape of the answer: **declare the network once in `fleet/inventory.nix` and
derive every consumer from it**. The module split between hosts is not the
problem; the problem is that the same fact (bellona's address, the share list,
who can reach what) is written in four places and drifts.

## What is true today (probed)

| host | house address | assigned by | tailnet |
|---|---|---|---|
| luna | 192.168.2.61 (wlp8s0) | DHCP | `luna.tail5b83ba.ts.net` / 100.108.28.67 |
| bellona | 192.168.2.59 (enp191s0) | DHCP | `dollnet.giraffa-richter.ts.net` / 100.80.221.70, shared into ethie's tailnet at 100.95.51.7 |
| phobos | 192.168.2.159 | static (DGX OS) | `phobos.tail5b83ba.ts.net` / 100.102.87.69 |
| deimos | none (192.168.100.11 / 192.168.101.11 fabrics) | static | none, reached via phobos |
| window | DHCP | DHCP | none |

Four things do not work the way the config implies:

1. **`packet.dog` from luna resolves to the public address** (142.126.203.146),
   so every request goes out to the WAN and hairpins back through the router.
   `nixos/bellona/ingress.nix` even says "or split DNS on the LAN" -- it was
   never configured.
2. **The shares are LAN-only.** `nixos/smb-client.nix` mounts
   `//192.168.2.59/...`; samba does bind `tailscale0`, but the address luna has
   for bellona on the tailnet (100.95.51.7) is a *shared node* address, and a
   shared node only exposes netstack services (`tailscale serve`, Tailscale SSH).
   Probe: `445` on 100.95.51.7 is refused, `443` and `22` are open. So a roaming
   machine cannot reach the shares over the tailnet as-is.
3. **phobos forwards but does not advertise.** `net.ipv4.ip_forward=1` is
   already set; `tailscale debug prefs` shows no advertised routes, so
   192.168.2.0/24 is not reachable from off-LAN devices.
4. **authelia gates everything from everywhere.** From the house, a fresh
   browser gets a two_factor prompt. grafana has `disable_login_form` and reads
   `Remote-User` from the forward-auth response, so it depends on authelia
   actually having a session -- a bypass rule answers 200 but with no user
   header, and grafana then has nobody to log in as.

## How other people structure multi-host dotfiles

Three shapes are common, and this repo already sits in the first one:

| shape | example | what it gives you | fit here |
|---|---|---|---|
| `hosts/<name>/` importing shared `modules/`, features gated by options | most personal repos (firecat53, the NixOS discourse examples) | per-host quirk isolation | already the shape here (`me.*` options, `nixos/<host>/`) |
| flake-parts inventory that generates `nixosConfigurations` from a host attrset | isabelroses' dotfiles with `easy-hosts`, digga's profiles/suites | host list in one place, deploy ledger | worth stealing only the inventory half; the flake is flakegen output |
| role/service graph across machines | clan-core `inventory` + `clan.services` | services declared once, assigned to machines | cannot model phobos/deimos/window or bellona's foreign flake (see `references/clan-core.md`) |

None of those frameworks fix the actual symptom. What fixes it is the thing clan
calls an inventory, implemented as plain data: one attrset that every module
reads. The repo already has the precedent -- `hosts.nix` is plain data consumed
by `identity.nix`; `nixos/bellona/registry.nix` already generates a vhost, an
auth rule and a dashboard card from one block, and it is the reason a new service
cannot be half-published. Extend that pattern to the network instead of adopting
a framework.

## Target design

| plane | who | how | auth |
|---|---|---|---|
| public | anything on the internet | Cloudflare A record -> router 443 -> caddy on 192.168.2.59 | authelia two_factor |
| house LAN | devices on 192.168.2.0/24 | direct L2 to 192.168.2.59 | authelia bypass from the LAN CIDR |
| tailnet | ethie's devices, anywhere | 192.168.2.0/24 routed via phobos | authelia bypass from 100.64.0.0/10 |

The important property: **one address and one name in all three planes**. On the
LAN the kernel picks the direct route; off-LAN the tailnet route via phobos wins.
No split-horizon DNS, no second hostname, no per-location config. The same
`https://media.packet.dog` works at home, at a cafe, and from a phone on cellular
(the last one via the public plane).

The tailnet row is the tailscale version of the design. Section 8 replaces it
with a WireGuard tunnel served by bellona, which drops the phobos hop entirely;
the rest of the shape (one name, one address, auth by network) is unchanged.

## 1. Inventory (`fleet/inventory.nix`)

New file: hosts, addresses, MACs, tailnet names, the share list, the LAN and
tailnet CIDRs. Plain data, no imports, importable from nixos / darwin /
home-manager without going through the module system -- the same trick
`hosts.nix` uses, and the reason it can be read from all three module types.

Consumers to switch over, one commit each, verifying `drvPath` equality where the
change is meant to be a no-op:

- `home-manager/ssh.nix` -- host blocks, `ProxyJump` targets, tailnet names.
- `nixos/smb-client.nix` -- mounts generated from `shares`.
- `nixos/bellona/storage.nix` -- samba shares generated from the same attr, so a
  share cannot exist on the server without a client entry (or vice versa).
- `nixos/bellona/observability.nix` -- scrape targets.
- `nixos/bellona/ingress.nix` -- `lanAddress`.
- `docs/` -- the table above, rendered by `just net-doc` if it is worth the
  recipe; `bin/net-check` reads the same file at runtime.

Start with `bin/net-check` (below) and the ssh/mount consumers. The registry
already proves the generated-from-one-block pattern works.

## 2. Subnet router on phobos

phobos is the right node: ethie's own tailnet, always on, on the house LAN, and
not a shared node. It makes 192.168.2.0/24 reachable from anywhere.

```sh
# on phobos, as root
printf 'net.ipv4.ip_forward=1\n' | sudo tee /etc/sysctl.d/99-tailscale-forward.conf
sudo sysctl -w net.ipv4.ip_forward=1
sudo tailscale set --advertise-routes=192.168.2.0/24
```

Then approve the route: admin console -> Machines -> phobos -> Edit route
settings -> 192.168.2.0/24. Until it is approved the route is advertised but
ignored, which is exactly the state `bin/net-check --remote` reports.

Caveats worth knowing before doing it:

- Every 192.168.2.0/24 packet from a roaming device now goes through phobos. If
  phobos is asleep, off-LAN devices lose the LAN plane (the public plane still
  works).
- This is a host change, not a nix change: DGX OS, so it lives in
  `/etc/sysctl.d` and tailscaled's prefs, not in the flake. Document it here and
  in the phobos notes; `net-check` is what catches it going missing.
- Do not rely on bellona's shared-node address (100.95.51.7) for anything but
  ssh and `tailscale serve`. Raw TCP is not proxied there.

## 3. `packet.dog` resolution

Split DNS in the tailnet, answered by bellona, with the LAN address:

```nix
# nixos/bellona/ingress.nix (or a small dns.nix next to it)
services.dnsmasq = {
  enable = true;
  settings = {
    port = 53;
    interface = [ "enp191s0" "tailscale0" ];
    bind-interfaces = true;
    no-resolv = true;
    server = [ "1.1.1.1" "9.9.9.9" ];
    address = [ "/${domain}/192.168.2.59" ];
  };
};
networking.firewall.allowedTCPPorts = [ 53 ];
# bellona currently has NO udp ports open at all; dnsmasq needs one.
networking.firewall.allowedUDPPorts = [ 53 ];
```

Clients get that answer through the tunnel, not through a tailnet setting: the
client module enables systemd-resolved and, when `wg0` comes up, runs

```
resolvectl dns wg0 10.13.13.1
resolvectl domain wg0 '~packet.dog'
```

so only `*.packet.dog` is routed to bellona's dnsmasq and every other name keeps
the machine's normal resolver. This is the durable version of split DNS: it needs
no tailnet entry, and it survives tailscale being removed. `~wg.packet.dog` still
follows the WAN address through the `server=` exception above, so the tunnel's own
endpoint keeps resolving to the public IP.

Why answer the LAN address and not the tailnet one: the tailnet address of a
shared node is not bindable on bellona (the box only owns 100.80.221.70 on
`tailscale0`), so caddy would have to bind `0.0.0.0` and fight `tailscale serve`
for `:443` on `tailscale0`. Answering 192.168.2.59 keeps caddy bound to the LAN
address, keeps `tailscale serve` for the hermes dashboard, and still reaches the
box from anywhere through phobos.

The public A record stays as it is, for phones and guests without tailscale.

## 4. Authelia for trusted networks

authelia matches `networks` against the first address in `X-Forwarded-For`
(caddy sets it to the real peer; caddy does not trust a client-supplied XFF by
default, so it cannot be spoofed). Rules are evaluated in order, first match
wins, so the trusted-network rule has to come before the two_factor rule:

```nix
definitions.network = {
  home = [ "192.168.2.0/24" ];
  tunnel = [ "10.13.13.0/24" ];
};
access_control = {
  default_policy = "deny";
  rules = [
    { domain = "auth.${domain}"; policy = "bypass"; }
    # grafana has no login form and reads Remote-User from the forward-auth
    # response. a bypass rule answers 200 without that header, so grafana
    # stays one_factor from trusted networks: no TOTP, but a real session.
    { domain = "grafana.${domain}"; networks = [ "home" "tunnel" ]; policy = "one_factor"; }
    { domain = protectedDomains; networks = [ "home" "tunnel" ]; policy = "bypass"; }
    { domain = protectedDomains; policy = "two_factor"; }
  ];
};
```

This is live in `nixos/bellona/ingress.nix` as of the wireguard commit. The same
file's ssh rules needed the tunnel CIDR too: traffic that stays on the box is not
NATed, so ssh from a tunnel client arrives with a `10.13.13.x` source and the
`nixos-fw-refuse` rule was dropping it (symptom: port 22 timed out over the
tunnel while 443 and 445 worked).

Security note, stated plainly: `bypass` from the house means the WiFi password
is the gate; `bypass` from the tailnet means the tailnet ACL is the gate. That is
the trade being made, and it is a reasonable one for a house with one user and
no guests. If it ever feels too loose, switch the network rule to `one_factor` --
the session cookie still covers every `*.packet.dog` vhost, so it is one prompt
per browser rather than one per app.

The rule is per-domain-list and there are no per-path bypasses (the standing rule
is that nothing is reachable publicly except through the portal); the only
carve-out is grafana, for the reason above.

## 5. Shares

`fleet/inventory.nix` lists the shares once. The server side
(`nixos/bellona/storage.nix`) and the client side (`nixos/smb-client.nix`) should
both read it, so:

- adding a share is one block, and it cannot exist on only one side;
- the client mount options (`x-systemd.automount`, `nofail`, `_netdev`, the
  agenix credential file) stay in one place;
- `music-ingest` is marked `clientMount = false`: it is the write side of the
  same directory, used by window's robocopy, and no nixos client mounts it.
  Without that flag the inventory claims a mount that does not exist -- which is
  what `net-check` reported before the flag was added.

Mounts keep the LAN address. With the phobos route up they work at home (direct
L2) and away (routed through phobos), with the same credential file. One
automount, one address, no fallback logic.

## 6. Addressing, and why not a VLAN

Addresses are DHCP today. The plan is a reservation per MAC in the router, not a
static address in nix:

| host | MAC | reserved address |
|---|---|---|
| bellona | 9c:bf:0d:00:e0:69 | 192.168.2.59 |
| luna | cc:5e:f8:0f:67:71 | 192.168.2.61 |
| phobos | 4c:bb:47:eb:73:e5 | 192.168.2.159 (already static) |

Why not static in the flake: luna and hermes are laptops. A static address on
`wlp8s0` breaks the moment they leave the house, and NetworkManager per-SSID
profiles would mean moving the wifi PSK into an agenix secret to keep the
profile declarative. A router reservation is one line in the router UI and
survives reinstalls. Bellona *could* be static in nix (wired, never moves), but
dahlia's flake owns that host's networking, so a reservation is the less
invasive option. If the router cannot do reservations, then bellona gets
`networking.networkmanager.ensureProfiles` with `method = "manual"` and luna
stays on DHCP.

No VLAN, for now. A VLAN needs a managed switch and an AP that maps SSIDs to
VLANs, plus firewall rules between the segments; the thing it buys is isolating
IoT and guests from the servers. The current /24 already has the segmentation
that matters done by source CIDR (ssh is LAN + tailnet only, samba is LAN +
tailnet only). Revisit if cameras, a guest network, or untrusted IoT arrive --
at that point the VLAN is worth the switch.

## 7. Verifying

`bin/net-check` compares `fleet/inventory.nix` against the live machines and
prints OK / DRIFT / FAIL per fact: local address, neighbour reachability, MAC
against the reservation, which interface the route to bellona uses, what
`packet.dog` resolves to, whether each client mount opens, whether authelia
bypasses from here, and (with `--remote`) whether phobos forwards and advertises
the LAN. It exits non-zero on drift, so it can gate a deploy.

`just net-check` and `just net-check-remote` run it. Expected output after this
design lands: every line OK, `path to bellona` says "via tailscale0 (tailnet
subnet route)" when the machine is away from the house.

## 8. WireGuard gateway (built on this branch)

The tunnel that replaces tailscale as the way ethie's devices reach the house.
bellona serves it; bellona's own tailscale client stays exactly as dahlia has it.

| file | what it is |
|---|---|
| `fleet/wireguard.nix` | the tunnel as data: subnet, endpoint, server public key, per-peer addresses and public keys |
| `secrets/wg-*.age` | the private halves, one per device, encrypted to that device's age identity |
| `nixos/bellona/wireguard.nix` | `wg0` server, `51820/udp`, MASQUERADE onto `enp191s0`, `ip_forward` |
| `nixos/wireguard-client.nix` | imported by `base-modules`; inert unless the host is named in `fleet/wireguard.nix` |
| `just wg-config <peer>` | renders a client config (paste into the WireGuard app) |

Design points worth keeping:

- **no default route.** the tunnel carries only `192.168.2.0/24`, so a dead
  tunnel cannot take the internet or DNS down.
- **NAT onto the LAN**, because the LAN hosts' gateway is the router and it
  knows nothing about `10.13.13.0/24`. A tunnel client looks like
  `192.168.2.59` to every service, which is also why authelia's house rule
  matches without adding the tunnel CIDR.
- **the endpoint is `wg.packet.dog:51820`**, which the existing ddns timer keeps
  pointed at the current WAN address. If split DNS for `packet.dog` ever lands,
  dnsmasq must forward this one name upstream or the endpoint resolves to the
  LAN address and the tunnel only comes up at home.
- **the LAN route wins over the wifi route at home** (metric 0 vs DHCP's 600),
  so while the tunnel is up the LAN plane depends on bellona being alive. It
  rides the LAN, so the detour is one hop and no bandwidth. If that ever bites,
  stop `wireguard-wg0.service` and the physical route takes over again.

Order of operations, and it matters:

1. on the router, forward **UDP 51820** to `192.168.2.59`. Nothing else new is
   exposed; wireguard drops any packet that is not a valid handshake, so the
   port does not look open to a scan.
2. switch **bellona first**: `nh os switch /home/shared/flake` (or the block in
   the skill). it needs `nix flake update ethie-dotfiles` first, because her
   machine flake pins this repo.
3. then switch luna/hermes. if a client comes up before the server, its
   `192.168.2.0/24` route points at a tunnel that never handshakes and the LAN
   goes dark until `sudo systemctl stop wireguard-wg0`.
4. iris: `just wg-config iris` into the WireGuard app (App Store / official
   DMG -- no Homebrew on that box).
5. android: `just wg-config android`, scan or paste.
6. verify from a hotspot: `wg show` shows a handshake, `ip route get
   192.168.2.59` says `dev wg0`, and `ssh ethernet@192.168.2.59` works.

Only after that is stable: drop `services.tailscale` from luna/hermes, point
`home-manager/ssh.nix` at LAN addresses instead of `*.ts.net`, unshare bellona
from ethie's tailnet, and turn the phobos route off (or never approve it). The
phobos hop exists only because a shared node cannot carry a subnet into
ethie's tailnet; with the tunnel it is dead weight.

## Per-machine checklist

**bellona** (dahlia's flake; ethie's module set)
1. dnsmasq as above, 53/tcp + 53/udp open, `address=/packet.dog/192.168.2.59`.
2. authelia `definitions.network` + the ordered rules.
3. samba shares generated from `fleet/inventory.nix` (paths already match).
4. caddy keeps `listenAddresses = [ lanAddress ]`; no `:443` on `tailscale0`.
5. verify: `curl -sI https://media.packet.dog` from luna (302 -> 200 after the
   rule), and `dig @192.168.2.59 media.packet.dog` from a tailnet peer.
6. wireguard: `nixos/bellona/wireguard.nix` is already imported by
   `bellona/default.nix`; the router needs UDP 51820 forwarded to the box, and
   `wg show` should list a peer per device once they handshake.

**phobos** (DGX OS, not nix)
1. `net.ipv4.ip_forward=1` persisted in `/etc/sysctl.d`.
2. `tailscale set --advertise-routes=192.168.2.0/24`.
3. Approve the route in the admin console.
4. verify: from luna off-LAN, `ip route get 192.168.2.59` -> `tailscale0`.

**luna / hermes / iris** (roaming, tailnet)
1. No config change: split DNS arrives with the tailnet DNS settings.
2. verify: `getent hosts media.packet.dog` -> 192.168.2.59; `just net-check`.
3. Mounts keep working at home and away once the phobos route is approved.
4. wireguard: `wg0` is generated from `fleet/wireguard.nix` (iris: the app).
   off-LAN, `wg show` should show a handshake and `ip route get 192.168.2.59`
   should say `dev wg0`. at home the tunnel still owns that route, which is the
   caveat in section 8.

**window** (LAN only, not nix)
1. Router reservation if it needs one; otherwise leave DHCP.
2. SMB by name, `\\bellona\music-ingest` for robocopy ingest. No tailscale.

**router**
1. DHCP reservations for bellona / luna (and window if it should be fixed).
2. Port forward 443 -> 192.168.2.59 (already in place).

## Open decisions

- `bypass` vs `one_factor` for the trusted-network rule (above): bypass is the
  "auto-authed from a known machine" behaviour, one_factor is the safer default.
- Whether bellona gets a static address in nix or stays on a reservation.
- Whether the LAN plane should keep samba open to the whole /24 or narrow it to
  the reserved addresses once the reservations exist.
