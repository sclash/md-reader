# Mermaid

Fenced `mermaid` blocks are parsed and laid out in Zig, then emitted as GPU primitives. No browser or Mermaid runtime is used.

## Supported diagram types

- `flowchart` / `graph` — TB/BT/LR/RL, 14 common node shapes, edges (`-->`, `---`, `-.->`, `==>`, `~~~`), labels, `&` chains, `o`/`x`/`<-->` markers, `:::` classes, `classDef`/`class`/`style`/`linkStyle` subsets, nested `subgraph id [title]`/`end`
- `sequenceDiagram` — participants/actors, ten arrow kinds, activations (`+`/`-` and explicit), notes, `loop`/`alt`/`opt`/`par` with sections and nesting, `autonumber`, titles
- `pie` — `pie [showData]`, `title`, `"label" : value` sections, right-hand legend, fixed 450 px chart, <1% slices folded out
- `classDiagram` / `classDiagram-v2` — classes, members/methods, annotations, quoted/`:::` names, labelled relations with multiplicities, notes, class styles
- `stateDiagram` / `stateDiagram-v2` — states with descriptions, `[*]` start/end pseudo-states, labelled transitions, notes, direction
- `erDiagram` — entities with typed attributes, `PK`/`FK`/`UK` keys and comments, relationships with cardinalities and role labels
- `gantt` — `dateFormat`, `axisFormat`, sections, excludes/includes, weekend settings, `after`/`until` dependencies, durations, tags, milestones; UTC-day calendar arithmetic

## Layout

- Flowcharts and structured diagrams use a Zig port of dagre's layered layout: acyclic, ranking (network simplex), normalization, ordering, Brandes–Köpf positioning, edge routing with `curveBasis`, and compound subgraphs.
- Sequence and pie use Mermaid 12's classic geometry; gantt uses a time-axis layout.
- Colors and fonts follow Mermaid's classic light/dark themes through `theme.Diagram`; a theme switch only redraws.

## Fallback behavior

Any of these fall back to the fence's source drawn as a muted code block:

- An unsupported Mermaid type (`sankey-beta`, `gitGraph`, `mindmap`, `timeline`, `journey`, `quadrantChart`, `requirementDiagram`, `C4…`, `block-beta`, `xychart-beta`, `packet-beta`, `radar-beta`, `architecture-beta`, `kanban`, …)
- A parse error or unsupported statement
- A limit (`limits.diagram_*`, e.g. 1 024 nodes, 2 048 edges, 64 clusters, 256 gantt tasks, or `diagrams_per_doc_max` = 32 rendered diagrams per document)

Source fallbacks do not spend a diagram slot, so they cannot starve later valid diagrams.

When the caret is in a fallback source block, the status line explains why:

- `Mermaid: unsupported diagram type (showing the source)`
- `Mermaid: diagram could not be drawn (showing the source)`

`:set wrap` also soft-wraps fallback source blocks.

## Wide diagrams and pan/zoom

- Every rendered diagram draws at 1× with a viewport clip. A diagram wider than the column keeps 1× text and pans horizontally instead of shrinking.
- Hints on a diagram enter pan/zoom mode (`f`/`F`): `hjkl` pan 40 CSS px, `+`/`=`/`-` step Chrome zoom levels anchored at the viewport center, `0` resets, Esc leaves and keeps the transform.
- One diagram per view; the state follows the diagram across layouts by top-level memo key and closes with a note if the diagram disappears.

## Known differences

- Diagram labels use mdr's body face (Noto Sans), not Mermaid's Trebuchet MS/browser fallback, so widths and wraps can differ.
- Cylinder, double-circle, and asymmetric flowchart shapes and dashed strokes on non-rectangular shapes are approximations.
- Per-subgraph `direction` is ignored; the root `rankdir` applies.
- Cluster-endpoint edges anchor to the first descendant rather than dagre's full shadow-vertex routing.
- Disconnected components can rank one step differently from Mermaid's tie-break.
- Gantt `todayMarker` is omitted; some date/axis options fall back to source.
