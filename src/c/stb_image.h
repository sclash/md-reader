/* stb_image (DESIGN §14): the C side of the image decoder, fed to translate-c.
 *
 * The implementation is one translation unit, `src/c/stb_image_impl.c`, compiled by build.zig
 * into a static library; this header exists only for the `c_stb` module, so no Zig file past
 * `src/image/decode.zig` sees a C type (ADR-015).
 *
 * Formats: PNG, JPEG, GIF (first frame) and BMP, as DESIGN §14 lists. Animated GIF decodes its
 * first frame. WebP and AVIF are not stb's; the wrapper reports them as unsupported.
 * No stdio paths: we always decode from bytes (a file, a `data:` URL, a cache entry).
 */
#ifndef MDR_C_STB_IMAGE_H
#define MDR_C_STB_IMAGE_H

#define STBI_NO_STDIO 1
#define STBI_ONLY_JPEG 1
#define STBI_ONLY_PNG 1
#define STBI_ONLY_BMP 1
#define STBI_ONLY_GIF 1

#include <stb_image.h>

#endif
