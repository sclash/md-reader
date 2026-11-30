/* translate-c entry point for HarfBuzz → module `c_hb`.
 * Imported only by src/text/hb.zig; no HarfBuzz type leaves that file.
 * hb-ft.h is left out on purpose: FreeType gets its own module (c_ft), and the two share the
 * font bytes (one mmap, owned by the HarfBuzz blob), not C types. */
#include <hb.h>
#include <hb-ot.h>
