/* translate-c entry point for SDL3 → module `c_sdl`.
 * Imported only by src/platform/{sdl,gpu}.zig; no SDL type may leak past the platform module. */
#include <SDL3/SDL.h>
