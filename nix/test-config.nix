# Settings fixture shared by nix/tests/config.nix and the flake checks.
# Its rendered TOML is tests/fixtures/nix-config.toml.
{
  theme = "solar";
  zoom = 1.25;
  remote_images = false;
  wrap = true;
  markdown_only = false;
  layout = {
    max_width_px = 980;
    min_width_px = 200;
    padding_px = 45;
    padding_narrow_px = 15;
    narrow_max_width_px = 767;
  };
  fonts = {
    body = [ "Noto Sans" "Arial" ];
    mono = [ "Liberation Mono" ];
  };
  keymap = {
    "J" = "5j";
    "<C-d>" = "<C-f>";
  };
  themes = {
    solar = {
      light = {
        bg_default = "#fdf6e3";
        syntax = {
          keyword = "#859900";
        };
        diagram = {
          node_fill = "#eee8d5";
        };
      };
      dark = {
        bg_default = "#002b36";
      };
    };
  };
}
