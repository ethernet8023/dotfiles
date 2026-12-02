# fleet/wireguard.nix -- the house tunnel, as data.
#
# bellona is the gateway; peers are ethie's devices. only the PUBLIC halves live
# here, so this file is safe to commit. the private halves are agenix secrets
# (`secrets/wg-*.age`, decryptable by the device itself), and `just wg-config
# <peer>` renders a client config from the two.
#
# phobos and deimos do not join: they are on the house LAN, so they are reached
# through the tunnel rather than being members of it. iris is darwin and uses
# the WireGuard app with the config this file renders.
{
  interface = "wg0";
  # the tunnel's own addressing. the LAN is a separate prefix (below) and is the
  # only thing that goes INTO the tunnel -- no default route, so a dead tunnel
  # cannot take the internet or DNS down.
  subnet = "10.13.13.0/24";
  lanCidr = (import ./inventory.nix).lan.cidr;
  listenPort = 51820;

  # the ddns timer upserts `*.packet.dog` from the current WAN address, so this
  # name follows the house IP without a second record. if split DNS for
  # packet.dog ever lands on bellona, dnsmasq must forward THIS name upstream
  # (`server=/wg.packet.dog/1.1.1.1`) or the endpoint resolves to the LAN
  # address and the tunnel only comes up at home.
  endpoint = "wg.packet.dog:51820";

  server = {
    address = "10.13.13.1/24";
    publicKey = "XjrwQf1PXWH0tNGcxH04zhMRBinXR06MD2sLprRv2Dg=";
    lanAddress = "192.168.2.59";
    # what a client points its resolver at while the tunnel is up, and the
    # domain that resolver is authoritative for (bellona's dnsmasq).
    dnsAddress = "10.13.13.1";
  };
  domain = (import ./inventory.nix).domain;

  # 10.13.13.0/24 is free on every box (the LAN is 192.168.2.0/24, docker uses
  # 172.x, the spark fabrics 192.168.100/101).
  peers = {
    luna = {
      address = "10.13.13.2/32";
      publicKey = "Mac5tYwH8YtwY6sObjdQ3TMQn/gT7I5A7yD5p/9ZshU=";
    };
    hermes = {
      address = "10.13.13.3/32";
      publicKey = "HTbRz4+PdB/ZoDHaJt8smQjNVuQrfoE7sF8WA0Euji4=";
    };
    iris = {
      address = "10.13.13.4/32";
      publicKey = "PrLbw34Y3s9tGQFFpImKQMh/I7RoSyY2fVYMmy9sOyE=";
    };
    android = {
      address = "10.13.13.5/32";
      publicKey = "ncAaXsIMdzwNcIOErB7K1Vup2Gu5gBh919ywJfnWCFk=";
    };
  };
}
