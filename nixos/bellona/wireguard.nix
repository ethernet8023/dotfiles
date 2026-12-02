# WireGuard gateway on bellona: the house tunnel that replaces tailscale as the
# way ethie's devices reach the LAN. bellona's own tailscale client is left
# alone -- it belongs to dahlia's tailnet, and a shared node carries only serve
# and Tailscale SSH, so it can never carry the LAN.
#
# one UDP port, and it is invisible to scanners: wireguard drops any packet that
# is not a valid handshake, so 51820 looks closed from the outside.
{ config, lib, ... }:
let
  cfg = config.me.bellona;
  wg = import ../../fleet/wireguard.nix;
  peers = lib.mapAttrsToList (_: p: {
    publicKey = p.publicKey;
    allowedIPs = [ p.address ];
  }) wg.peers;
in
{
  config = lib.mkIf cfg.enable {
    age.secrets.wg-server = {
      file = ../../secrets/wg-server.age;
      owner = "root";
      mode = "0400";
    };

    # the router must forward this one port; nothing else is exposed.
    networking.firewall.allowedUDPPorts = [ wg.listenPort ];

    # forward tunnel traffic onto the house LAN. NAT rather than a route because
    # the LAN hosts' gateway is the router and it knows nothing about
    # 10.13.13.0/24; with NAT a tunnel client looks like 192.168.2.59 to every
    # service on the box, which is also what makes authelia's house rule match.
    networking.nat = {
      enable = true;
      internalInterfaces = [ wg.interface ];
      # mkDefault: dahlia's flake owns this host, and if it already configures
      # nat, her externalInterface wins instead of colliding with mine.
      externalInterface = lib.mkDefault "enp191s0";
    };
    boot.kernel.sysctl."net.ipv4.ip_forward" = 1;

    networking.wireguard.interfaces.${wg.interface} = {
      ips = [ wg.server.address ];
      listenPort = wg.listenPort;
      privateKeyFile = config.age.secrets.wg-server.path;
      peers = peers;
    };
  };
}
