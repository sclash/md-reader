# Home Manager module (ADR-096): installs mdr and manages the per-user config.toml from typed
# Nix settings, or points it at an external file via mkOutOfStoreSymlink.
{ config, lib, pkgs, ... }:
let
  cfg = config.programs.mdr;
  configLib = import ./config.nix { inherit lib; };

  # Home Manager's home.file keys are relative to the home directory.
  configHomeRelative =
    lib.removePrefix "${config.home.homeDirectory}/" config.xdg.configHome;
  configTarget = "${configHomeRelative}/mdr/config.toml";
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
    settings = lib.mkOption {
      type = lib.types.nullOr configLib.settingsType;
      default = null;
      description = ''
        mdr config.toml options (ADR-095 schema) generated into
        $XDG_CONFIG_HOME/mdr/config.toml. Mutually exclusive with configFile.
      '';
    };
    configFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Absolute path to an existing config.toml (for example
        ~/dotfiles/mdr/config.toml); linked into
        $XDG_CONFIG_HOME/mdr/config.toml with mkOutOfStoreSymlink. Mutually exclusive with
        settings.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [ cfg.package ];
    home.file = lib.optionalAttrs (cfg.configFile != null) {
      "${configTarget}".source = config.lib.file.mkOutOfStoreSymlink cfg.configFile;
    } // lib.optionalAttrs (cfg.settings != null) {
      "${configTarget}".source =
        pkgs.writeText "mdr-config.toml" (configLib.render (configLib.validate cfg.settings));
    };
    assertions = [
      {
        assertion = !(cfg.settings != null && cfg.configFile != null);
        message = "programs.mdr: settings and configFile are mutually exclusive";
      }
      {
        assertion = cfg.configFile == null || lib.hasPrefix "/" cfg.configFile;
        message = "programs.mdr.configFile must be an absolute path";
      }
    ];
  };
}
