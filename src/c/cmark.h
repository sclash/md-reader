/* translate-c entry point for vendored cmark-gfm → module `c_cmark`.
 * Imported only by src/md/cmark.zig; no cmark type leaves that file.
 * The library is compiled from the pinned tarball (build.zig.zon) by build.zig, not linked
 * from the system. CMARK_GFM_STATIC_DEFINE is defined there and for translate-c, so the
 * export macros are empty. The extension headers expose the runtime node-type variables
 * (CMARK_NODE_TABLE, …) and the table/tasklist queries. */
#include "cmark-gfm.h"
#include "cmark-gfm-extension_api.h"
#include "cmark-gfm-core-extensions.h"
#include "table.h"
#include "strikethrough.h"
#include "autolink.h"
#include "tasklist.h"
/* Private: the parser's reference map, read by the `mdr_refs` postprocess callback (ADR-044). */
#include "parser.h"
#include "references.h"
#include "registry.h"