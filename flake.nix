# Do not modify! This file is generated.
# One exception: If you use a different template than "flake.in.nix" set
#                its relative path through the first argument to inputs.flakegen.

{
  description = "ethie's nice lil nix config :3";
  inputs = {
    agenix = {
      inputs.nixpkgs.follows = "nixpkgs";
      url = "github:ryantm/agenix";
    };
    albedo.url = "git+https://tangled.org/okami.mom/albedo?rev=7eb1e1e348737a807304a32fbd22c9234400bf75";
    base16.url = "github:SenchoPens/base16.nix";
    camoufox-nix.url = "github:maximoffua/camoufox-nix";
    catppuccin-userstyles-export = {
      flake = false;
      url = "file+https://github.com/catppuccin/userstyles/releases/download/all-userstyles-export/import.json";
    };
    catppuccin-userstyles-lib = {
      flake = false;
      url = "file+https://userstyles.catppuccin.com/lib/std/v1.less";
    };
    flakegen.url = "github:jorsn/flakegen";
    fw-inputmodule = {
      inputs.nixpkgs.follows = "nixpkgs";
      url = "github:caffineehacker/nix?dir=flakes/inputmodule-rs";
    };
    hermes-agent.url = "github:NousResearch/hermes-agent/780d5a3313d7e1f64c0a0f3ec6b644d50f156e90";
    home-manager = {
      inputs.nixpkgs.follows = "nixpkgs";
      url = "github:nix-community/home-manager";
    };
    hypr-contrib = {
      inputs.nixpkgs.follows = "nixpkgs";
      url = "github:hyprwm/contrib";
    };
    nix-darwin = {
      inputs.nixpkgs.follows = "nixpkgs";
      url = "github:nix-darwin/nix-darwin";
    };
    nixcord = {
      inputs.nixpkgs.follows = "nixpkgs";
      url = "github:4evy/nixcord";
    };
    nixos-hardware = {
      inputs.nixpkgs.follows = "nixpkgs";
      url = "github:NixOS/nixos-hardware";
    };
    nixpkgs.url = "github:nixos/nixpkgs/master";
    noctalia = {
      inputs.nixpkgs.follows = "nixpkgs";
      url = "github:noctalia-dev/noctalia";
    };
    noctalia-appmenu = {
      inputs.nixpkgs.follows = "nixpkgs";
      url = "github:yolo-labz/noctalia-appmenu";
    };
    nur = {
      inputs.nixpkgs.follows = "nixpkgs";
      url = "github:nix-community/NUR";
    };
    pyproject-build-systems = {
      inputs.nixpkgs.follows = "nixpkgs";
      url = "github:pyproject-nix/build-system-pkgs";
    };
    pyproject-nix = {
      inputs.nixpkgs.follows = "nixpkgs";
      url = "github:pyproject-nix/pyproject.nix";
    };
    tapbridge = {
      inputs.nixpkgs.follows = "nixpkgs";
      url = "github:ethernet8023/tapbridge";
    };
    uv2nix = {
      inputs.nixpkgs.follows = "nixpkgs";
      url = "github:pyproject-nix/uv2nix";
    };
    vscode-ext = {
      inputs.nixpkgs.follows = "nixpkgs";
      url = "github:nix-community/nix-vscode-extensions";
    };
    vscode-server.url = "github:nix-community/nixos-vscode-server";
    yazi-plugins = {
      inputs.nixpkgs.follows = "nixpkgs";
      url = "github:lordkekz/nix-yazi-plugins";
    };
  };
  nixConfig.extra-deprecated-features = [ "broken-string-escape" ];
  outputs = inputs: inputs.flakegen ./flake.in.nix inputs;
}