# Eval-time tests for the NixOS and home-manager modules. Returns true or throws.
{ lib, pkgs }:
let
  homeModule = import ../home-manager-module.nix;
  nixosModule = import ../nixos-module.nix;
  testSettings = import ../test-config.nix;
  expected = builtins.readFile ../../tests/fixtures/nix-config.toml;

  homeStub = {
    options = {
      home.homeDirectory = lib.mkOption { type = lib.types.str; default = "/home/u"; };
      home.file = lib.mkOption { type = lib.types.attrsOf lib.types.anything; default = { }; };
      home.packages = lib.mkOption { type = lib.types.listOf lib.types.anything; default = [ ]; };
      xdg.configHome = lib.mkOption { type = lib.types.str; default = "/home/u/.config"; };
      assertions = lib.mkOption { type = lib.types.listOf lib.types.anything; default = [ ]; };
      lib = lib.mkOption {
        type = lib.types.raw;
        default = {
          file.mkOutOfStoreSymlink = path: "mkOutOfStoreSymlink:${path}";
        };
      };
    };
  };

  evalHome = extra:
    (lib.evalModules {
      specialArgs = { inherit pkgs; };
      modules = [ homeStub homeModule ] ++ extra;
    }).config;

  homeEnabled = evalHome [{ config.programs.mdr.enable = true; }];
  homeSettings = evalHome [{
    config = {
      programs.mdr.enable = true;
      programs.mdr.settings = testSettings;
    };
  }];
  homeConfigFile = evalHome [{
    config = {
      programs.mdr.enable = true;
      programs.mdr.configFile = "/home/u/dotfiles/mdr/config.toml";
    };
  }];
  homeBoth = evalHome [{
    config = {
      programs.mdr.enable = true;
      programs.mdr.settings = testSettings;
      programs.mdr.configFile = "/home/u/dotfiles/mdr/config.toml";
    };
  }];
  homeRelative = evalHome [{
    config = {
      programs.mdr.enable = true;
      programs.mdr.configFile = "relative/config.toml";
    };
  }];

  evalNixos = extra:
    (lib.evalModules {
      specialArgs = { inherit pkgs; };
      modules = [
        {
          options.environment.systemPackages =
            lib.mkOption { type = lib.types.listOf lib.types.anything; default = [ ]; };
        }
        nixosModule
      ] ++ extra;
    }).config;

  nixosEnabled = evalNixos [{ config.programs.mdr.enable = true; }];
  nixosDisabled = evalNixos [ ];

  failedAssertions = cfg: lib.filter (a: !a.assertion) cfg.assertions;

  target = ".config/mdr/config.toml";
  ok = cond: msg: if cond then true else throw ("nix/tests/modules.nix: " + msg);

  checks = [
    (builtins.length homeEnabled.home.packages == 1 && (builtins.head homeEnabled.home.packages).pname == "mdr")
    (homeSettings.home.file ? ${target})
    (homeSettings.home.file.${target}.source.text == expected)
    (homeConfigFile.home.file.${target}.source == "mkOutOfStoreSymlink:/home/u/dotfiles/mdr/config.toml")
    (builtins.length (failedAssertions homeBoth) == 1)
    (lib.hasInfix "mutually exclusive" (builtins.head (failedAssertions homeBoth)).message)
    (builtins.length (failedAssertions homeRelative) == 1)
    (lib.hasInfix "absolute path" (builtins.head (failedAssertions homeRelative)).message)
    (builtins.length nixosEnabled.environment.systemPackages == 1 && (builtins.head nixosEnabled.environment.systemPackages).pname == "mdr")
    (nixosDisabled.environment.systemPackages == [ ])
  ];
in
if lib.all (x: x) checks then true
else throw "nix/tests/modules.nix: one or more module checks failed"
