# NixOS module (ADR-096): installs mdr system-wide. Per-user config.toml is managed by the
# home-manager module (or an explicit MDR_CONFIG via mdr.override { settings }).
{ config, lib, pkgs, ... }:
let
  cfg = config.programs.mdr;
in
{
  options.programs.mdr = {
    enable = lib.mkEnableOption "mdr Markdown reader";
    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ./package.nix { inherit pkgs; };
      defaultText = lib.literalExpression "pkgs.callPackage ./package.nix { inherit pkgs; }";
      description = "The mdr package to install.";
    };
  };

  config.environment.systemPackages = lib.mkIf cfg.enable [ cfg.package ];
}
