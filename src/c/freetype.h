/* translate-c entry point for FreeType → module `c_ft`.
 * Imported only by src/text/ft.zig; no FreeType type leaves that file.
 * FreeType reads the font bytes HarfBuzz already mapped (hb.Font.bytes), so it never opens a file. */
#include <ft2build.h>
#include FT_FREETYPE_H
#include FT_OUTLINE_H
