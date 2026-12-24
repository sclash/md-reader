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

      # The package workflow lives in nix/package.nix (ADR-096): the flake and a GitHub release
      # source tarball both call it with pkgs.callPackage.
      mdr = pkgs.callPackage ./nix/package.nix { inherit pkgs; };
      mdrConfigured = mdr.override { settings = import ./nix/test-config.nix; };
      tokens = import ./nix/tokens.nix;
      configTests = import ./nix/tests/config.nix { inherit lib; };
      moduleTests = import ./nix/tests/modules.nix { inherit lib pkgs; };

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
        MDR_GRAMMAR_DIR = mdr.passthru.grammars;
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
        LD_LIBRARY_PATH = lib.makeLibraryPath mdr.passthru.runtimeLibs;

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
      checks.${system} = {
        mdr = mdr;
        mdr-config = pkgs.runCommand "mdr-config-check" { } ''
          test -f ${mdrConfigured}/share/mdr/config.toml
          diff -u ${./tests/fixtures/nix-config.toml} ${mdrConfigured}/share/mdr/config.toml
          grep -q MDR_CONFIG ${mdrConfigured}/bin/mdr
          test "$(${mdrConfigured}/bin/mdr --version)" = "mdr ${mdr.version}"
          touch $out
        '';
        mdr-config-eval =
          if configTests then
            pkgs.runCommand "mdr-config-eval-check" { } "touch $out"
          else
            throw "nix/tests/config.nix failed";
        mdr-config-tokens = pkgs.runCommand "mdr-config-tokens-check" { } ''
          export XDG_CONFIG_HOME=$PWD/xdg HOME=$PWD/home
          ${mdr}/bin/mdr --write-config
          cfg=$XDG_CONFIG_HOME/mdr/config.toml
          ${lib.concatStringsSep "\n" (map (token: "grep -q '^${token} = ' \"$cfg\"") (tokens.root ++ tokens.syntax ++ tokens.diagram))}
          touch $out
        '';
        mdr-modules-eval =
          if moduleTests then
            pkgs.runCommand "mdr-modules-eval-check" { } "touch $out"
          else
            throw "nix/tests/modules.nix failed";
      };
      nixosModules.default = ./nix/nixos-module.nix;
      homeManagerModules.default = ./nix/home-manager-module.nix;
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
