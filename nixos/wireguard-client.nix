# WireGuard client for the house tunnel. any nixos host named in
# fleet/wireguard.nix gets wg0 pointing at bellona; every other host is inert.
#
# the tunnel carries ONLY 192.168.2.0/24 -- no default route -- so a dead tunnel
# cannot take the internet or DNS down with it, and it does not fight anything
# else that wants the default route.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  wg = import ../fleet/wireguard.nix;
  name = config.networking.hostName;
  peer = wg.peers.${name} or null;
in
{
  config = lib.mkIf (peer != null) {
    age.secrets."wg-${name}" = {
      file = ../secrets/wg-${name}.age;
      owner = "root";
      mode = "0400";
    };

    # per-link DNS: only *.packet.dog goes to bellona's dnsmasq, so the portal
    # resolves to the LAN address (direct at home, tunneled away) while every
    # other name keeps the local resolver. this is what replaces a tailnet
    # split-DNS entry -- no tailscale involved, and it survives tailscale going
    # away. resolved also disables resolvconf, which tailscale was using.
    services.resolved.enable = true;

    networking.wireguard.interfaces.${wg.interface} = {
      ips = [ peer.address ];
      privateKeyFile = config.age.secrets."wg-${name}".path;
      peers = [
        {
          publicKey = wg.server.publicKey;
          endpoint = wg.endpoint;
          # the house LAN is the only thing routed into the tunnel. note this
          # route wins over the wifi route at home (metric 0 vs the DHCP
          # route's 600), so while the tunnel is up the LAN plane depends on
          # bellona being alive; the tunnel itself rides the LAN, so the detour
          # costs one hop and no bandwidth.
          allowedIPs = [ wg.lanCidr ];
          # keeps the NAT mapping on the router alive from behind a hotel wifi
          persistentKeepalive = 25;
        }
      ];
      postSetup = ''
        ${pkgs.systemd}/bin/resolvectl dns ${wg.interface} ${wg.server.dnsAddress}
        ${pkgs.systemd}/bin/resolvectl domain ${wg.interface} '~${wg.domain}'
      '';
    };

    # replies arrive from 192.168.2.0/24 on wg0; strict reverse-path filtering
    # would drop them.
    networking.firewall.checkReversePath = "loose";
  };
}
