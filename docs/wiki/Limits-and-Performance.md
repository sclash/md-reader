# Limits and Performance

All capacities are compile-time constants in `src/limits.zig`. Hitting a limit produces an explicit error or a documented fallback; queues, caches, and arenas never grow without a cap.

## Performance budgets

| Metric | Budget | Current status (v0.1.0) |
|---|---|---|
| Cold start → first frame, 50 KB README | ≤ 100 ms | ≈ 55 ms |
| Open in running instance (IPC) → first frame | ≤ 30 ms | ≈ 3.6 ms |
| Edit-to-photon, 200 KB doc, one paragraph changed | p50 ≤ 8 ms, p99 ≤ 16 ms | p50 ≈ 3.8 ms, p99 ≈ 4.3 ms |
| Frame CPU while scrolling at 4K | ≤ 4 ms, 0 allocations | ≤ ~1 ms on tested rows, 0 allocations |
| Idle CPU | 0% | no timers unless animating |
| Binary (ReleaseSmall, stripped, excl. system libs) | ≤ 3 MB | 2 967 408 B (≈ 2.83 MiB, 98%) |
| RSS, 50 KB README open | ≤ 60 MB (excl. GPU driver) | ≈ 44–53 MiB measured; tracked as a budget |

These are enforced by `zig build bench` and `zig build size`; a regression past a budget is treated as a failing check.

## Selected limits

| Limit | Value | Meaning |
|---|---|---|
| `docs_max` | 64 | Open/tracked documents |
| `windows_max` / `tabs_per_window_max` | 16 / 64 | OS windows / tabs per window |
| `doc_bytes_max` | 32 MiB | Larger files are refused |
| `parse_arena_bytes` | 2 GiB | cmark parse arena; exhaustion is a clean "too complex" error |
| `ir_arena_bytes` / `ir_strings_bytes` | 1 GiB / 64 MiB | IR tables / string copies |
| `ir_blocks_max` / `ir_runs_max` / `ir_links_max` / `ir_headings_max` | 8 M / 16 M / 2 M / 512 k | Explicit IR count caps |
| `layout_viewport_first_bytes_min` / `layout_refine_blocks_max` | 1 MiB / 64 | Viewport-first layout threshold / blocks refined per background slice |
| `layout_height_px_max` | 2²⁴ px | Document/paragraph position limit (i32 in 1/64 px) |
| `layout_nesting_max` | 64 | Deeper containers lay out flat |
| `workers_max` | 4 | Parse/raster workers: min(4, cores − 1), at least 1 |
| `ipc_clients_max` | 16 | Concurrent IPC clients |
| `watches_max` / `image_watches_per_doc_max` | 64 × 33 / 32 | Watched paths / local images watched per doc |
| `glyph_atlas_px` | 2048² R8 + 2048² RGBA8 | Glyph and colour-emoji atlas pages |
| `glyph_atlas_entries` | 32 768 per page | Atlas slots |
| `shape_cache_entries` / `shape_cache_bytes` | 65 536 / 8 MiB | Shape cache |
| `font_faces_max` | 512 | Primary + fallback faces |
| `image_cache_bytes` / `gpu_texture_bytes` | 256 MiB / 256 MiB | Decoded bitmap and GPU texture LRUs |
| `image_encoded_bytes_max` / `image_pixels_max` | 32 MiB / 64 MP | Image decode caps |
| `document_images_max` | 1 024 | Resolved images per document |
| `draw_instances_max` | 262 144 per frame | Instance buffer cap |
| `render_png_width_px_max` / `render_png_height_px_max` | 8 192 / 16 384 | Headless PNG output |
| `grammars_max` | 64 | Resident tree-sitter grammars |
| `highlight_cache_entries_max` / `highlight_cache_spans_max` | bounded fixed pools | Highlight span cache |
| `diagrams_per_doc_max` | 32 | Rendered Mermaid scenes per document |
| `diagram_nodes_max` / `diagram_edges_max` / `diagram_clusters_max` | 1 024 / 2 048 / 64 | Mermaid graph limits |
| `config_bytes_max` / `config_line_bytes_max` | 64 KiB / 256 B | Config file/line caps |
| `keymap_entries_max` / `keymap_lhs_keys_max` / `keymap_rhs_keys_max` | 64 / 4 / 32 | Normal-mode maps |
| `clipboard_bytes_max` | 32 MiB | Maximum yank; larger yanks fail with a note |
| `details_max` | 256 | Remembered `<details>` toggles |
| `display_scale_min` / `display_scale_max` | 0.25 / 4 | Display/CLI scale range |

The complete table and rationale live in [`docs/DESIGN.md` §3](../DESIGN.md#3-limits-and-memory-model).

## Memory model notes

- Bounded arenas reserve virtual address space and commit pages on touch; resetting keeps a bounded number of touched pages (`parse_arena_retain_bytes` = 64 MiB) for the next parse.
- Frame building, input handling, and re-rendering unchanged blocks perform zero allocations; tests assert this with a counting allocator.
- The ReleaseSmall build omits unwind tables (the binary budget counts stripped output).
