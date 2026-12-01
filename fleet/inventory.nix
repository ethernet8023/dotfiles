# fleet/inventory.nix -- plain data, not a module. network facts for the fleet:
# who is where, how they are reached, and what one host exports to the others.
#
# nothing derives from this yet except bin/net-check. the plan (docs/networking.md)
# is for home-manager/ssh.nix, nixos/smb-client.nix and bellona's samba / ingress /
# observability modules to read it, so an address or a share is declared once and
# the client and the server side cannot drift apart.
#
# plain data on purpose: importable from nixos, darwin and home-manager modules
# without recursing through the module system, same trick as hosts.nix. identity
# facts (username, home) stay in hosts.nix; this file is only the network.
{
  domain = "packet.dog";

  lan = {
    cidr = "192.168.2.0/24";
    gateway = "192.168.2.1";
    # bellona answers `*.packet.dog` for tailnet clients (split DNS); the public
    # A record still points at the WAN for anything without tailscale.
    dns = "192.168.2.59";
  };

  tailnets = {
    # ethie's own tailnet
    ethie = {
      name = "tail5b83ba.ts.net";
      cidr = "100.64.0.0/10";
    };
    # dahlia's tailnet; bellona lives here and is shared into ethie's
    dahlia = {
      name = "giraffa-richter.ts.net";
      cidr = "100.64.0.0/10";
    };
  };

  # addresses are DHCP today. the plan is a reservation per MAC in the router,
  # recorded here so net-check can tell drift from a typo. `lan = null` means
  # the host roams and has no fixed house address.
  hosts = {
    luna = {
      role = "desktop";
      os = "nixos";
      roam = true;
      lan = "192.168.2.61";
      mac = "cc:5e:f8:0f:67:71";
      tailnetName = "luna.tail5b83ba.ts.net";
      tailnetIp = "100.108.28.67";
    };
    hermes = {
      role = "laptop";
      os = "nixos";
      roam = true;
      lan = null;
      mac = null; # not probed while asleep
      tailnetName = "hermes.tail5b83ba.ts.net";
      tailnetIp = null;
    };
    iris = {
      role = "laptop";
      os = "darwin";
      roam = true;
      lan = null;
      mac = null;
      tailnetName = "iris.tail5b83ba.ts.net";
      tailnetIp = "100.113.175.113";
    };
    bellona = {
      role = "server";
      os = "nixos-foreign"; # dahlia's flake; ethie's modules graft onto it
      roam = false;
      lan = "192.168.2.59";
      mac = "9c:bf:0d:00:e0:69";
      tailnetName = "dollnet.giraffa-richter.ts.net";
      tailnetIp = "100.80.221.70";
      # the address luna reaches it on. a shared node only exposes netstack
      # services (serve, ssh) on this address -- raw TCP such as SMB is NOT
      # reachable there, which is why clients use the LAN address and the
      # tailnet route instead.
      sharedIntoEthie = "100.95.51.7";
    };
    phobos = {
      role = "server";
      os = "dgx"; # not nix; configured by hand, see docs/networking.md
      roam = false;
      lan = "192.168.2.159";
      mac = "4c:bb:47:eb:73:e5";
      tailnetName = "phobos.tail5b83ba.ts.net";
      tailnetIp = "100.102.87.69";
      # advertises the house LAN into the tailnet so 192.168.2.0/24 works from
      # anywhere. this is what makes the single packet.dog answer work off-LAN.
      subnetRouter = true;
    };
    deimos = {
      role = "server";
      os = "dgx";
      roam = false;
      lan = null; # only on the phobos-deimos fabrics
      mac = null;
      tailnetName = null;
      tailnetIp = null;
      via = "phobos";
      fabrics = [
        "192.168.100.11"
        "192.168.101.11"
      ];
    };
    window = {
      role = "desktop";
      os = "windows";
      roam = false;
      lan = null; # DHCP, no reservation yet
      mac = null;
      tailnetName = null;
      tailnetIp = null;
    };
  };

  # shares bellona exports. the samba module and the client automounts should
  # both be generated from this, so a share cannot exist on one side only.
  shares = {
    music = {
      host = "bellona";
      path = "/tank/music/library";
      readOnly = true;
    };
    music-ingest = {
      host = "bellona";
      path = "/tank/music/library";
      readOnly = false;
      # write side of the same directory, for bulk ingest from window's
      # robocopy. no nixos client mounts it, so it is server-side only.
      clientMount = false;
    };
    rekordbox = {
      host = "bellona";
      path = "/srv/rekordbox";
      readOnly = false;
    };
    vault = {
      host = "bellona";
      path = "/tank/vault";
      readOnly = false;
    };
  };
}
