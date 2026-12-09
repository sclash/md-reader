/* The one stb_image implementation unit (build.zig compiles this file into a static library).
 * The format macros must match src/c/stb_image.h, or the library's symbols would disagree with
 * the translated declarations. */
#define STBI_NO_STDIO 1
#define STBI_ONLY_JPEG 1
#define STBI_ONLY_PNG 1
#define STBI_ONLY_BMP 1
#define STBI_ONLY_GIF 1

#define STB_IMAGE_IMPLEMENTATION
#include <stb_image.h>
