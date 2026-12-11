# tree-sitter runtime 0.26.8 (vendored)

Upstream: <https://github.com/tree-sitter/tree-sitter/releases/tag/v0.26.8> (MIT, see `LICENSE`).
The exact tarball fetched for this copy has sha256 `e6826b7533ec3a885aba598377a6d20b5a6321ff3db76968e960c2352d3a5077` (SRI
`sha256-5oJrdTPsOohaulmDd6bSC1pjIf89t2lo6WDCNS06UHc=`).

Only `lib/include` and `lib/src` are vendored: `src/lib.c` is the one translation unit the build
compiles (DESIGN §11, ADR-073). The release tarball also ships a `build.zig` written against a
different Zig API; Zig's package manager would run it and fail, so this runtime is in-tree rather
than a `build.zig.zon` dependency. Update it by copying a new release's `lib/include` and `lib/src`
over `include/` and `src/`, then recording the version here and in `build.zig`.

`build.zig` compiles with the upstream Makefile's flags. The language ABI range is 13–15
(`TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION`/`TREE_SITTER_LANGUAGE_VERSION`).
