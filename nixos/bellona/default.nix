# the container half: everything that serves or stores ethie's data. this is
# imported by nixos/bellona-container.nix, which is built from this flake as
# nixosConfigurations.ethie-homelab and run as an nspawn container on dahlia's
# box. none of these modules are evaluated by dahlia's flake.
#
# hermes-webapp.nix is NOT here: it is a home-manager setting, and the hm half
# stays on the host (hermes-agent, qbt and cctrack are user units, and `hermes`
# has to stay runnable over ssh as ethernet).
{ ... }:
{
  imports = [
    ../bellona-options.nix
    ./storage.nix
    ./registry.nix
    ./ingress.nix
    ./observability.nix
    ./apps.nix
    ./forge.nix
    ./debrid.nix
  ];
}
