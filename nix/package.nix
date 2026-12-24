# The mdr package (ADR-091), callable from the flake and from a GitHub release source tarball:
#   pkgs.callPackage (import (mdrSrc + "/nix/package.nix")) { inherit pkgs; }
# An optional `settings` attrset (ADR-096) validates and renders config.toml into the store
# and wraps mdr with MDR_CONFIG pointing at it.
{ lib, pkgs, source ? ../., settings ? null }:
let
  # The package and `mdr --version` read the same `build.zig.zon` field.
  version = let
    needle = ".*\\.version = \"([^\"]+)\".*";
    text = lib.concatStringsSep " " (lib.splitString "\n" (builtins.readFile (source + "/build.zig.zon")));
  in builtins.head (builtins.match needle text);

  # Grammars for M6, laid out as <dir>/<lang>/{parser,queries/highlights.scm}.
  # Shipped binaries never hardcode this path: the package's wrapper sets MDR_GRAMMAR_DIR and
  # the dev shell exports the same directory for the tests (DESIGN §11).
  # nixpkgs' tree-sitter-typescript package installs only `parser` (its installPhase copies
  # `queries/` only when the source root has it, and this package's build root does not);
  # upstream's queries/ is the reference highlights.scm, so the dev shell overlays it (ADR-074).
  grammarLangs = [
    "zig" "c" "rust" "python" "javascript" "typescript" "bash"
    "json" "yaml" "toml" "lua" "go" "diff"
  ];
  grammars = pkgs.linkFarm "mdr-grammars" (
    map (l:
      let pkg = pkgs.tree-sitter-grammars."tree-sitter-${l}";
      in {
        name = l;
        path = if l == "typescript" then
          pkgs.runCommand "tree-sitter-typescript-with-queries" { } ''
            mkdir -p $out/queries
            ln -s ${pkg}/parser $out/parser
            # The TypeScript grammar is a superset of JavaScript: the JS query covers
            # strings, templates, variables and functions, then the TS query adds types and
            # TS-only keywords. Later rules win equal-priority ties (ADR-074).
            cat ${pkgs.tree-sitter-grammars.tree-sitter-javascript}/queries/highlights.scm \
              > $out/queries/highlights.scm
            cat ${pkg.src}/queries/highlights.scm \
              >> $out/queries/highlights.scm
          ''
        else pkg;
      }) grammarLangs
  );

  # Libraries SDL3 dlopen()s at runtime (Vulkan loader, Wayland client, xkbcommon, libdecor, dbus).
  runtimeLibs = with pkgs; [
    vulkan-loader
    wayland
    libxkbcommon
    libdecor
    dbus
  ];

  # Zig package dependencies, unpacked into the project-local package directory
  # (`ZIG_LOCAL_PKG_DIR`, one directory per hash string in build.zig.zon) so the Nix build
  # never needs the network. The fixed-output hashes are NAR hashes of the unpacked sources.
  zigDep = name: url: hash: pkgs.fetchzip { inherit name url hash; };
  translateC = zigDep "translate-c-cfac21f3" "https://codeberg.org/ziglang/translate-c/archive/cfac21f3199b2b02ce3fd7db652aa456421fe4ab.tar.gz" "sha256-s3kHcl0SEgpTrPsjpzUsQS/6YDCfLCflj/HkIU59Kk0=";
  # translate-c depends on arocc through its own build.zig.zon; its package cache entry must be
  # present too, or the build tries to fetch it.
  aro = zigDep "arocc-630d99ed" "https://codeberg.org/ziglang/arocc/archive/630d99ed60fe61ccabe721f1af60881f8b2adde3.tar.gz" "sha256-lG+T8svTkI3pHJrgTNccZS5sU2pMOMTs2gZ8qbTH5dQ=";
  # `zig fetch` unpacks a package that has a build.zig.zon through its `.paths`; mirror that
  # for the two Codeberg packages (the only dependencies with one) so the directories match
  # Zig's own cache.
  translateCSrc = pkgs.runCommand "translate-c-pkg" { } ''
    mkdir -p $out/test
    for p in build build.zig build.zig.zon src lib LICENSE README.md; do
      cp -r ${translateC}/$p $out/
    done
    cp ${translateC}/test/cases.zig $out/test/
    chmod -R u+w $out
  '';
  aroSrc = pkgs.runCommand "arocc-pkg" { } ''
    mkdir -p $out
    for p in build build.zig build.zig.zon src include LICENSE LICENSE-UNICODE README.md; do
      cp -r ${aro}/$p $out/
    done
    chmod -R u+w $out
  '';
  zigDeps = pkgs.linkFarm "mdr-zig-deps" [
    { name = "translate_c-2.0.2-Q_BUWvBNBwDnyehSiuAJmdFcMYHYGA-Jc3KiYdrV2Dqx"; path = translateCSrc; }
    { name = "aro-0.0.0-JSD1QvCRNwC2O1Jkop9TO6sXb1U1vhrH8FnYK1VdEMKn"; path = aroSrc; }
    { name = "N-V-__8AAIuGFwCDY5KV5N1dywmWPs03hcME8Qr7iTqVgyTY"; path = zigDep "cmark-gfm-0.29.0.gfm.14" "https://github.com/github/cmark-gfm/archive/refs/tags/0.29.0.gfm.14.tar.gz" "sha256-Y4BXjrvTDCV/vO6ThyCFAhRwNG6BAzhprNu9x5XVcTs="; }
    { name = "N-V-__8AAHLaDwA6r_qFRpDGVHX7kTSrJDf2CDsNZR7sYHcV"; path = zigDep "gemoji-v4.1.0" "https://github.com/github/gemoji/archive/refs/tags/v4.1.0.tar.gz" "sha256-vs/ltvNzctK6mlKy+fxeVANfiQqueLBr3OvblyRNGvo="; }
    { name = "N-V-__8AAMqZAgBrE2y9BjIUvEZ7tR20nBsw4LY3x4eyd2HO"; path = zigDep "github-markdown-css-5.9.0" "https://registry.npmjs.org/github-markdown-css/-/github-markdown-css-5.9.0.tgz" "sha256-qOYpX8iAZuePeATbhHofac1H2dvszGzi6b5CT9SmULo="; }
    { name = "N-V-__8AAMNjVQBtQqFTqLXf4ajZ6COgMe1AG_STJHG4jkdj"; path = zigDep "stb-6b5799b" "https://github.com/nothings/stb/archive/6b5799bae8a1fe3792691ef4b72ae26434c3e799.tar.gz" "sha256-mfsRj/uWJ6NQpwbndGjHwDwqNomAWgaC+/kVR9nPL98="; }
    { name = "N-V-__8AALTnFAB93VPkBtGKCE69YdGkTIrugOr7GYqsTi4U"; path = zigDep "lunasvg-v3.5.0" "https://github.com/sammycage/lunasvg/archive/refs/tags/v3.5.0.tar.gz" "sha256-eSkYkxdV5L31cIJtH6cVfQU2nguA3BPCQXnIMnColek="; }
  ];

  # mdr initializes only SDL_INIT_VIDEO (window, input, clipboard, SDL_GPU). SDL3's audio and
  # tray backends would otherwise put pipewire -> ffmpeg into the closure, and its Wayland file
  # dialogs pin a real zenity (GTK4 -> GStreamer -> OpenAL, ~900 MiB); mdr never opens dialogs,
  # so a tiny stub replaces zenity. libdecor's GTK plugin would add GTK3 (293 MiB); the cairo
  # plugin is enough for SDL's window decorations.
  libdecorMinimal = pkgs.libdecor.overrideAttrs (old: {
    mesonFlags = (old.mesonFlags or [ ]) ++ [ "-Dgtk=disabled" "-Ddbus=disabled" ];
  });
  sdl3Minimal = pkgs.sdl3.override {
    alsaSupport = false;
    jackSupport = false;
    pipewireSupport = false;
    pulseaudioSupport = false;
    sndioSupport = false;
    traySupport = false;
    libdecor = libdecorMinimal;
    zenity = pkgs.writeShellScriptBin "zenity" ''
      echo "mdr does not use SDL's file dialogs" >&2
      exit 1
    '';
  };

  desktopItem = pkgs.makeDesktopItem {
    name = "mdr";
    desktopName = "mdr";
    genericName = "Markdown Reader";
    comment = "Read GitHub-flavored Markdown with a native GPU renderer";
    exec = "mdr %f";
    icon = "mdr";
    terminal = false;
    categories = [ "Utility" "Viewer" ];
    mimeTypes = [ "text/markdown" "text/x-markdown" ];
  };
  mdrIcon = pkgs.writeText "mdr.svg" ''
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
      <rect width="64" height="64" rx="12" fill="#0d1117"/>
      <path d="M14 46V18h6l12 14 12-14h6v28h-6V28L32 41 20 28v18z" fill="#f0f6fc"/>
    </svg>
  '';

  configLib = import ./config.nix { inherit lib; };
  configText =
    if settings == null then null
    else configLib.render (configLib.validate settings);
  configFile =
    if configText == null then null
    else pkgs.writeText "mdr-config.toml" configText;

  mdr = pkgs.stdenv.mkDerivation {
    pname = "mdr";
    inherit version;
    src = source;
    strictDeps = true;
    nativeBuildInputs = [
      pkgs.zig_0_17.hook
      pkgs.pkg-config
      pkgs.glslang
      pkgs.makeWrapper
    ];
    buildInputs = [
      sdl3Minimal
    ] ++ (with pkgs; [
      harfbuzz
      freetype
      fontconfig
      libunibreak
      vulkan-loader
      vulkan-headers
    ]);
    # The package is the ReleaseSmall build (the 3 MB size budget) for baseline x86_64;
    # Zig's hook would otherwise pass --release=safe.
    dontSetZigDefaultFlags = true;
    zigBuildFlags = [ "--release=small" "-Dcpu=baseline" ];
    preConfigure = ''
      export ZIG_LOCAL_PKG_DIR="$TMPDIR/zig-pkg"
      cp -rL ${zigDeps} "$ZIG_LOCAL_PKG_DIR"
      chmod -R u+w "$ZIG_LOCAL_PKG_DIR"
    '';
    postInstall = ''
      runHook prePostInstall
      mkdir -p $out/libexec
      mv $out/bin/mdr $out/libexec/mdr
      ${lib.optionalString (configFile != null) "install -Dm644 ${configFile} $out/share/mdr/config.toml"}
      makeWrapper $out/libexec/mdr $out/bin/mdr \
        --set MDR_GRAMMAR_DIR ${grammars} \
        ${lib.optionalString (configFile != null) "--set MDR_CONFIG $out/share/mdr/config.toml"} \
        --prefix LD_LIBRARY_PATH : ${lib.makeLibraryPath [
          pkgs.vulkan-loader
          pkgs.wayland
          pkgs.libxkbcommon
          libdecorMinimal
          pkgs.dbus
        ]}
      install -Dm644 ${desktopItem}/share/applications/mdr.desktop \
        $out/share/applications/mdr.desktop
      install -Dm644 ${mdrIcon} $out/share/icons/hicolor/scalable/apps/mdr.svg
      runHook postPostInstall
    '';
    doInstallCheck = true;
    installCheckPhase = ''
      runHook preInstallCheck
      test "$($out/bin/mdr --version)" = "mdr ${version}"
      runHook postInstallCheck
    '';
    passthru = {
      inherit grammars runtimeLibs configFile;
    };
    meta = {
      description = "Native GPU Markdown reader that looks like GitHub";
      longDescription = "A fast, native Markdown reader with GitHub's GFM look, syntax highlighting, math, Mermaid diagrams and images, Vim keys and live reload.";
      homepage = "https://github.com/sclash/md-reader";
      mainProgram = "mdr";
      platforms = lib.platforms.linux;
    };
  };
in
mdr
