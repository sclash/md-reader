/* C interface to the vendored lunasvg (ADR-013): the SVG renderer is C++, translate-c is not.
 * One opaque document, one render into caller-owned RGBA8, one font registration. */
#ifndef MDR_C_LUNASVG_SHIM_H
#define MDR_C_LUNASVG_SHIM_H

#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct mdr_svg_document mdr_svg_document;

/* `lunasvg_version()`, e.g. 30500 for 3.5.0. */
int mdr_svg_version(void);

/* Parses `length` bytes of SVG. NULL when the XML or the root element is not usable. */
mdr_svg_document* mdr_svg_load(const char* data, size_t length);
void mdr_svg_destroy(mdr_svg_document* document);

/* The intrinsic size in CSS pixels (the root's width/height or its viewBox). */
float mdr_svg_width(const mdr_svg_document* document);
float mdr_svg_height(const mdr_svg_document* document);

/* Renders the document into `rgba` (width × height, RGBA8, straight alpha, row-major) with the
 * intrinsic aspect ratio, then converts lunasvg's premultiplied ARGB in place. False on failure;
 * the buffer is unchanged then. */
bool mdr_svg_render(const mdr_svg_document* document, int width, int height, unsigned char* rgba);

/* Registers a font file as the fallback face for every family (the empty family). True on
 * success. Called once, before the workers start; lunasvg's font cache is mutexed. */
bool mdr_svg_add_font_face(const char* filename, size_t length);

#ifdef __cplusplus
}
#endif

#endif
