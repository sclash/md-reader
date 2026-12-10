/* The only C++ file of ours (ADR-013). It wraps lunasvg's C++ API in the C interface of
 * `lunasvg_shim.h`, which translate-c turns into the `c_lunasvg` module for `src/image/svg.zig`. */
#include "lunasvg.h"
#include "lunasvg_shim.h"

#include <new>
#include <string>
#include <utility>

struct mdr_svg_document {
    std::unique_ptr<lunasvg::Document> document;
};

extern "C" int mdr_svg_version(void)
{
    return lunasvg_version();
}

extern "C" mdr_svg_document* mdr_svg_load(const char* data, size_t length)
{
    if (data == nullptr || length == 0)
        return nullptr;
    auto document = lunasvg::Document::loadFromData(data, length);
    if (!document)
        return nullptr;
    // `-fno-exceptions`: a throwing allocation would terminate the process; a null document is the
    // decoder's documented "cannot decode" result instead.
    return new (std::nothrow) mdr_svg_document{std::move(document)};
}

extern "C" void mdr_svg_destroy(mdr_svg_document* document)
{
    delete document;
}

extern "C" float mdr_svg_width(const mdr_svg_document* document)
{
    return document ? document->document->width() : 0.f;
}

extern "C" float mdr_svg_height(const mdr_svg_document* document)
{
    return document ? document->document->height() : 0.f;
}

extern "C" bool mdr_svg_render(const mdr_svg_document* document, int width, int height, unsigned char* rgba)
{
    if (document == nullptr || rgba == nullptr || width <= 0 || height <= 0)
        return false;
    const auto intrinsic_width = document->document->width();
    const auto intrinsic_height = document->document->height();
    if (!(intrinsic_width > 0.f) || !(intrinsic_height > 0.f))
        return false;
    // A caller-owned surface: no second allocation for the raster, and `convertToRGBA()` turns
    // lunasvg's premultiplied ARGB32 in place.
    lunasvg::Bitmap bitmap(rgba, width, height, width * 4);
    if (bitmap.isNull())
        return false;
    const lunasvg::Matrix matrix(width / intrinsic_width, 0, 0, height / intrinsic_height, 0, 0);
    document->document->render(bitmap, matrix);
    bitmap.convertToRGBA();
    return true;
}

extern "C" bool mdr_svg_add_font_face(const char* filename, size_t length)
{
    if (filename == nullptr || length == 0)
        return false;
    const std::string path(filename, length);
    // The empty family is lunasvg's last-resort fallback: any family list that finds nothing
    // (Verdana, Geneva, DejaVu Sans, sans-serif on a machine without them) reaches this face.
    return lunasvg_add_font_face_from_file("", false, false, path.c_str());
}
