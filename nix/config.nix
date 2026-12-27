# Typed Nix settings for mdr's config.toml (ADR-095) and the bounded TOML renderer (ADR-096).
# Pure: takes nixpkgs' lib and returns settingsType, validate, render.
{ lib }:
let
  tokens = import ./tokens.nix;

  mkOption = lib.mkOption;
  types = lib.types;

  builtinThemes = [ "system" "light" "dark" ];
  themeNameRe = "^[A-Za-z0-9_-]{1,32}$";
  colorRe = "^#[0-9a-fA-F]{6}([0-9a-fA-F]{2})?$";

  colorType = types.addCheck types.str (s: builtins.match colorRe s != null);
  fontFamilyType = types.addCheck types.str (s: builtins.stringLength s <= 128);
  fontListType = types.addCheck (types.listOf fontFamilyType) (xs: builtins.length xs <= 16);
  numberType = types.addCheck (types.either types.int types.float) (n: n >= 0.5 && n <= 3.0);

  tokenOptions = names:
    builtins.listToAttrs (map (name: {
      inherit name;
      value = mkOption { type = types.nullOr colorType; default = null; };
    }) names);

  variantType = types.submodule {
    options = (tokenOptions tokens.root) // {
      syntax = mkOption {
        type = types.nullOr (types.submodule { options = tokenOptions tokens.syntax; });
        default = null;
      };
      diagram = mkOption {
        type = types.nullOr (types.submodule { options = tokenOptions tokens.diagram; });
        default = null;
      };
    };
  };

  themeType = types.submodule {
    options = {
      light = mkOption { type = types.nullOr variantType; default = null; };
      dark = mkOption { type = types.nullOr variantType; default = null; };
    };
  };

  layoutOptions = {
    max_width_px = mkOption { type = types.nullOr (types.ints.between 200 16384); default = null; };
    min_width_px = mkOption { type = types.nullOr (types.ints.between 64 16384); default = null; };
    padding_px = mkOption { type = types.nullOr (types.ints.between 0 4096); default = null; };
    padding_narrow_px = mkOption { type = types.nullOr (types.ints.between 0 4096); default = null; };
    narrow_max_width_px = mkOption { type = types.nullOr (types.ints.between 0 16384); default = null; };
  };

  fontsOptions =
    builtins.listToAttrs (map (role: {
      name = role;
      value = mkOption { type = types.nullOr fontListType; default = null; };
    }) [ "body" "mono" "emoji" "math" ]);

  settingsType = types.submodule {
    options = {
      theme = mkOption { type = types.nullOr types.str; default = null; };
      zoom = mkOption { type = types.nullOr numberType; default = null; };
      remote_images = mkOption { type = types.nullOr types.bool; default = null; };
      wrap = mkOption { type = types.nullOr types.bool; default = null; };
      markdown_only = mkOption { type = types.nullOr types.bool; default = null; };
      layout = mkOption {
        type = types.nullOr (types.submodule { options = layoutOptions; });
        default = null;
      };
      fonts = mkOption {
        type = types.nullOr (types.submodule { options = fontsOptions; });
        default = null;
      };
      keymap = mkOption { type = types.nullOr (types.attrsOf types.str); default = null; };
      themes = mkOption { type = types.nullOr (types.attrsOf themeType); default = null; };
    };
  };

  evalSettings = settings:
    (lib.evalModules {
      modules = [
        {
          options.mdrSettings = mkOption {
            type = settingsType;
            default = { };
          };
        }
        { config.mdrSettings = settings; }
      ];
    }).config.mdrSettings;

  fail = msg: builtins.throw ("mdr Nix settings: " + msg);

  validThemeName = name:
    builtins.match themeNameRe name != null && !(lib.elem name builtinThemes);

  validate = settings:
    let
      s = evalSettings settings;
      themeNames = if s.themes == null then [ ] else builtins.attrNames s.themes;
      keyNames = if s.keymap == null then [ ] else builtins.attrNames s.keymap;
      badThemeNames = builtins.filter (n: !validThemeName n) themeNames;
      badLhs = builtins.filter (k: k == "" || builtins.match "[0-9].*" k != null) keyNames;
      layout = s.layout;
      effectiveMax = if layout != null && layout.max_width_px != null then layout.max_width_px else 980;
      effectiveMin = if layout != null && layout.min_width_px != null then layout.min_width_px else 200;
      fontProblems =
        if s.fonts == null then [ ]
        else lib.concatLists (map (role:
          let list = s.fonts.${role}; in
          if list == null then [ ]
          else
            lib.optional (builtins.length list > 16) "fonts.${role} has more than 16 families"
            ++ lib.optional (lib.any (f: builtins.stringLength f > 128) list)
              "fonts.${role} has a family longer than 128 bytes"
        ) [ "body" "mono" "emoji" "math" ]);
      checks = [
        {
          ok = builtins.length themeNames <= 8;
          msg = "at most 8 named themes are allowed";
        }
        {
          ok = badThemeNames == [ ];
          msg = "invalid or reserved theme name(s): ${lib.concatStringsSep ", " badThemeNames}";
        }
        {
          ok = s.theme == null || lib.elem s.theme builtinThemes || lib.elem s.theme themeNames;
          msg = "theme \"${toString s.theme}\" is not a built-in or defined theme";
        }
        {
          ok = effectiveMin <= effectiveMax;
          msg = "layout.min_width_px (${toString effectiveMin}) must be <= layout.max_width_px (${toString effectiveMax})";
        }
        {
          ok = builtins.length keyNames <= 64;
          msg = "at most 64 keymap mappings are allowed";
        }
        {
          ok = badLhs == [ ];
          msg = "keymap lhs must be non-empty and not start with a count digit: ${lib.concatStringsSep ", " (map builtins.toJSON badLhs)}";
        }
        {
          ok = fontProblems == [ ];
          msg = lib.concatStringsSep "; " fontProblems;
        }
      ];
      failed = builtins.filter (c: !c.ok) checks;
    in
    if failed == [ ] then s else fail (builtins.head failed).msg;

  toBool = b: if b then "true" else "false";

  trimTrailingZeros = s:
    if lib.hasSuffix "0" s then trimTrailingZeros (lib.removeSuffix "0" s) else s;

  formatZoom = n:
    let
      raw = builtins.toString n;
      withDot = if builtins.match ".*\\..*" raw != null then raw else raw + ".0";
      trimmed = trimTrailingZeros withDot;
    in
    if lib.hasSuffix "." trimmed then trimmed + "0" else trimmed;

  tokenLines = names: attrset:
    let
      present = lib.filterAttrs (_: v: v != null) (lib.getAttrs names attrset);
    in
    map (name: "${name} = ${builtins.toJSON present.${name}}")
      (builtins.attrNames present);

  variantSections = themeName: variantName: variant:
    let
      rootLines = tokenLines tokens.root variant;
      syntax = variant.syntax;
      diagram = variant.diagram;
      syntaxLines = if syntax == null then [ ] else tokenLines tokens.syntax syntax;
      diagramLines = if diagram == null then [ ] else tokenLines tokens.diagram diagram;
      header = path: "[${path}]\n";
    in
    lib.optional (rootLines != [ ])
      (header "themes.${themeName}.${variantName}" + lib.concatStringsSep "\n" rootLines)
    ++ lib.optional (syntaxLines != [ ])
      (header "themes.${themeName}.${variantName}.syntax" + lib.concatStringsSep "\n" syntaxLines)
    ++ lib.optional (diagramLines != [ ])
      (header "themes.${themeName}.${variantName}.diagram" + lib.concatStringsSep "\n" diagramLines);

  render = checked:
    let
      s = checked;
      rootLines =
        lib.optional (s.theme != null) "theme = ${builtins.toJSON s.theme}"
        ++ lib.optional (s.zoom != null) "zoom = ${formatZoom s.zoom}"
        ++ lib.optional (s.remote_images != null) "remote_images = ${toBool s.remote_images}"
        ++ lib.optional (s.wrap != null) "wrap = ${toBool s.wrap}"
        ++ lib.optional (s.markdown_only != null) "markdown_only = ${toBool s.markdown_only}";
      layoutLines =
        if s.layout == null then [ ]
        else
          let l = s.layout; in
          lib.optional (l.max_width_px != null) "max_width_px = ${builtins.toString l.max_width_px}"
          ++ lib.optional (l.min_width_px != null) "min_width_px = ${builtins.toString l.min_width_px}"
          ++ lib.optional (l.padding_px != null) "padding_px = ${builtins.toString l.padding_px}"
          ++ lib.optional (l.padding_narrow_px != null) "padding_narrow_px = ${builtins.toString l.padding_narrow_px}"
          ++ lib.optional (l.narrow_max_width_px != null) "narrow_max_width_px = ${builtins.toString l.narrow_max_width_px}";
      fontsLines =
        if s.fonts == null then [ ]
        else
          lib.concatLists (map (role:
            lib.optional (s.fonts.${role} != null)
              "${role} = [${lib.concatMapStringsSep ", " builtins.toJSON s.fonts.${role}}]"
          ) [ "body" "mono" "emoji" "math" ]);
      keymapLines =
        if s.keymap == null then [ ]
        else
          map (name: "${builtins.toJSON name} = ${builtins.toJSON s.keymap.${name}}")
            (builtins.attrNames s.keymap);
      themeSections =
        if s.themes == null then [ ]
        else
          lib.concatLists (map (themeName:
            let t = s.themes.${themeName}; in
            (if t.light == null then [ ] else variantSections themeName "light" t.light)
            ++ (if t.dark == null then [ ] else variantSections themeName "dark" t.dark)
          ) (builtins.attrNames s.themes));
      groups =
        lib.optional (rootLines != [ ]) (lib.concatStringsSep "\n" rootLines)
        ++ lib.optional (layoutLines != [ ]) ("[layout]\n" + lib.concatStringsSep "\n" layoutLines)
        ++ lib.optional (fontsLines != [ ]) ("[fonts]\n" + lib.concatStringsSep "\n" fontsLines)
        ++ lib.optional (keymapLines != [ ]) ("[keymap]\n" + lib.concatStringsSep "\n" keymapLines)
        ++ themeSections;
      header = "# Generated by the mdr Nix package; edit the Nix options instead.";
    in
    if groups == [ ] then header + "\n"
    else header + "\n" + lib.concatStringsSep "\n\n" groups + "\n";
in
{
  inherit settingsType validate render;
}
