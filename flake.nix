{
  description = "mdr: a native GPU Markdown reader (Zig 0.17, SDL3/SDL_GPU)";

  # nixos-26.05 has no zig_0_17 (only up to zig_0_16), so we track unstable; flake.lock pins the revision.
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      lib = pkgs.lib;

      # New Computer Modern Math is the family GitHub's MathJax renders with (ADR-081, the user's
      # choice). The nixpkgs package also ships text faces, so pin only the regular MATH font: the
      # text fallback chain, and therefore the non-math goldens, must not move.
      newcmMath = pkgs.runCommand "newcm-math" { } ''
        install -Dm644 ${pkgs.newcomputermodern}/share/fonts/opentype/public/NewCMMath-Regular.otf \
          $out/share/fonts/opentype/NewCMMath-Regular.otf
      '';
      # Pinned font set. Goldens must never depend on the host's fonts, so FONTCONFIG_FILE points
      # at a fonts.conf that only knows these directories. GitHub's stacks resolve on Linux to
      # Noto Sans (body), Liberation Mono (code) and Noto Color Emoji; CJK and math fonts are added.
      fonts = with pkgs; [
        noto-fonts
        noto-fonts-cjk-sans
        noto-fonts-color-emoji
        liberation_ttf
        lmmath
        newcmMath
      ];
      # Hermetic on purpose: no <include>. nixpkgs' makeFontsConf includes /etc/fonts/conf.d, which on
      # NixOS adds the host's font directories and (through 50-user.conf) ~/.config/fontconfig, so
      # `monospace` resolved to the user's JetBrains Mono and two noto-fonts versions were visible.
      # mdr names its families explicitly (DESIGN §5). The one alias is for Chromium's reference
      # renders: GitHub's `g-emoji` asks for Apple/Segoe emoji fonts, which a stock desktop's
      # fontconfig (45-generic.conf) maps to Noto Color Emoji; without it Chromium falls back to
      # Liberation Mono metrics for the emoji box (M2 task 5b, user's choice).
      fontsConf = pkgs.writeText "mdr-fonts.conf" ''
        <?xml version="1.0"?>
        <!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
        <fontconfig>
        ${lib.concatMapStrings (f: "  <dir>${f}</dir>\n") fonts}  <cachedir prefix="xdg">fontconfig</cachedir>
        ${lib.concatMapStrings (family: "  <alias binding=\"same\"><family>${family}</family><prefer><family>Noto Color Emoji</family></prefer></alias>\n") [ "Apple Color Emoji" "Segoe UI Emoji" "Segoe UI Symbol" ]}</fontconfig>
      '';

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

      # The package and the binary's `--version` read the same `build.zig.zon` field.
      version = let
        needle = ".*\\.version = \"([^\"]+)\".*";
        text = lib.concatStringsSep " " (lib.splitString "\n" (builtins.readFile ./build.zig.zon));
      in builtins.head (builtins.match needle text);

      # MathJax reference (ADR-079, dev-only): the npm distribution's combined `tex-svg` component
      # and the separate font component it loads from `loader.paths.fonts`. Pinned by URL + hash
      # because nixpkgs' `mathjax` package has neither the combined components nor the font package
      # (checked against 4.1.3); the version is the one the reference pages were reviewed with.
      mathjaxVersion = "4.1.3";
      mathjaxRef = pkgs.runCommand "mdr-mathjax-ref-${mathjaxVersion}" { } ''
        mkdir -p $out/mathjax $out/fonts/mathjax-newcm-font
        tar xzf ${pkgs.fetchurl {
          url = "https://registry.npmjs.org/mathjax/-/mathjax-${mathjaxVersion}.tgz";
          hash = "sha256-txCfUW89hC3mK5XWU+NfoJdtwiNwaip3RA5/dyPwxU0=";
        }} -C $out/mathjax --strip-components=1
        tar xzf ${pkgs.fetchurl {
          url = "https://registry.npmjs.org/@mathjax/mathjax-newcm-font/-/mathjax-newcm-font-${mathjaxVersion}.tgz";
          hash = "sha256-h9e4acaiphadmlOsxOq2yEapy+EXUnOCJkYbtQcMi4g=";
        }} -C $out --strip-components=1 package/svg.js package/svg
        mv $out/svg.js $out/fonts/mathjax-newcm-font/svg.js
        mv $out/svg $out/fonts/mathjax-newcm-font/svg
      '';

      # Libraries SDL3 dlopen()s at runtime (Vulkan loader, Wayland client, xkbcommon, libdecor).
      runtimeLibs = with pkgs; [
        vulkan-loader
        wayland
        libxkbcommon
        libdecor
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

      mdr = pkgs.stdenv.mkDerivation {
        pname = "mdr";
        inherit version;
        src = ./.;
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
          makeWrapper $out/libexec/mdr $out/bin/mdr \
            --set MDR_GRAMMAR_DIR ${grammars} \
            --prefix LD_LIBRARY_PATH : ${lib.makeLibraryPath [
              pkgs.vulkan-loader
              pkgs.wayland
              pkgs.libxkbcommon
              libdecorMinimal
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
        meta = {
          description = "Native GPU Markdown reader that looks like GitHub";
          longDescription = "A fast, native Markdown reader with GitHub's GFM look, syntax highlighting, math, Mermaid diagrams and images, Vim keys and live reload.";
          homepage = "https://github.com/sclash/md-reader";
          mainProgram = "mdr";
          platforms = lib.platforms.linux;
        };
      };

      devShell = pkgs.mkShell {
        name = "mdr";
        # Tools (run at build time).
        nativeBuildInputs = with pkgs; [
          zig_0_17
          pkg-config
          glslang # glslangValidator: GLSL 450 → SPIR-V
          vulkan-tools # vulkaninfo, for debugging the lavapipe setup
          hyperfine
          gdb
          valgrind
          neovim # `zig build nvim-test`: the editors/nvim plugin, headless (ADR-042)
        ];
        # Libraries we link (pkg-config's setup hook puts their .pc files on PKG_CONFIG_PATH).
        buildInputs = with pkgs; [
          sdl3
          harfbuzz
          freetype
          fontconfig
          libunibreak
          vulkan-loader
          vulkan-headers
        ];

        FONTCONFIG_FILE = fontsConf;
        MDR_GRAMMAR_DIR = grammars;
        # SVG text (ADR-013): lunasvg gets a pinned DejaVu Sans (shields.io names it, and it has ☕).
        # Kept out of fontsConf so the text stack's fallback chain, and therefore the goldens, do not
        # change; the SVG renderer registers this file explicitly.
        MDR_SVG_FONT = "${pkgs.dejavu_fonts}/share/fonts/truetype/DejaVuSans.ttf";
        # Software Vulkan for headless tests. `zig build golden` sets VK_DRIVER_FILES to this for its
        # own runs only, so `zig build run` still uses the real GPU driver from /run/opengl-driver.
        MDR_LAVAPIPE_ICD = "${pkgs.mesa}/share/vulkan/icd.d/lvp_icd.${pkgs.stdenv.hostPlatform.uname.processor}.json";
        # MathJax for the reference renders (ADR-079): `gh-reference.sh --mathjax` loads
        # `tex-svg.js` from MDR_MATHJAX_DIR and the font component under MDR_MATHJAX_FONTS.
        MDR_MATHJAX_DIR = "${mathjaxRef}/mathjax";
        MDR_MATHJAX_FONTS = "${mathjaxRef}/fonts";
        VK_LAYER_PATH = "${pkgs.vulkan-validation-layers}/share/vulkan/explicit_layer.d";
        LD_LIBRARY_PATH = lib.makeLibraryPath runtimeLibs;

        shellHook = ''
          echo "mdr dev shell: $(zig version), fonts pinned via FONTCONFIG_FILE"
        '';
      };
    in
    {
      packages.${system} = {
        default = mdr;
        inherit mdr;
      };
      checks.${system}.mdr = mdr;
      devShells.${system} = {
        default = devShell;
        # Reference-render tools (dev-only, heavy: pulls in a headless Chromium). Used from M8 on.
        refs = pkgs.mkShell {
          inputsFrom = [ devShell ];
          inherit (devShell) FONTCONFIG_FILE MDR_GRAMMAR_DIR MDR_LAVAPIPE_ICD MDR_SVG_FONT VK_LAYER_PATH LD_LIBRARY_PATH MDR_MATHJAX_DIR MDR_MATHJAX_FONTS;
          packages = [ pkgs.mermaid-cli ];
        };
      };
    };
}
