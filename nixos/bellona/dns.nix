# Split DNS for the portal. Devices that use the tunnel (or sit on the house
# LAN) resolve `*.packet.dog` to the LAN address, so a browser at home takes the
# direct path instead of hairpinning through the WAN -- which is what makes
# authelia's house rule match instead of showing a two_factor prompt.
#
# the public A record is untouched: phones and guests without the tunnel still
# resolve the WAN address and use the public plane.
{ config, lib, ... }:
let
  cfg = config.me.bellona;
in
{
  config = lib.mkIf cfg.enable {
    services.dnsmasq = {
      enable = true;
      settings = {
        port = 53;
        # lo so local tools can query it; wg0 is the tunnel, tailscale0 for any
        # device that reaches the box that way.
        interface = [
          "lo"
          "enp191s0"
          "wg0"
          "tailscale0"
        ];
        bind-interfaces = true;
        no-resolv = true;
        # the portal answers with the LAN address: direct at home, routed
        # through the tunnel away.
        address = [ "/${cfg.domain}/${cfg.lanAddress}" ];
        # the tunnel endpoint must keep following the WAN address, or a client
        # resolves its own endpoint to the LAN and the tunnel only comes up at
        # home. this domain is more specific than the address= above, so it wins.
        server = [
          "/wg.${cfg.domain}/1.1.1.1"
          "1.1.1.1"
          "9.9.9.9"
        ];
      };
    };

    # wg0 has to exist before dnsmasq binds it, or the unit fails on boot.
    systemd.services.dnsmasq.after = [ "wireguard-wg0.service" ];
    systemd.services.dnsmasq.wants = [ "wireguard-wg0.service" ];

    networking.firewall.allowedTCPPorts = [ 53 ];
    networking.firewall.allowedUDPPorts = [ 53 ];
  };
}
