# Math

`mdr` contains its own bounded TeX math engine using the OpenType MATH table via HarfBuzz (`hb_ot_math_*`). It does not use a browser or JavaScript.

## Syntax

- Inline: `$…$` — opening `$` is not followed by whitespace; closing `$` is not preceded by whitespace and not followed by a digit.
- Inline code-style: `` $`…`$ ``
- Display: `$$…$$`
- Fenced math block: ```` ```math ````

`\$` is a literal dollar. Math is implemented as a cmark inline extension, so emphasis never sees `_` or `*` inside math.

## Supported constructs

- Atoms and spacing: ord, op, bin, rel, open, close, punct, inner; TeX's 4/5 mu binary/relation spacing; literal atoms classed
- Fractions, radicals (`\sqrt[n]{…}`), sub/superscripts
- Accents: `\hat`, `\bar`, `\vec`, `\tilde`, `\dot`
- Fonts/styles: `\mathbf`, `\mathrm`, `\mathit`, `\mathbb`, `\mathcal`, text styles D/T/S/SS
- Delimiters: `\left…\right`
- Big operators with limits, display operator variants (∫ 2×, ∑/∏ 1.4×)
- `\text`, spacing commands, `\operatorname`, standard named functions (`\sin`, `\log`, …)
- Environments: `matrix`, `pmatrix`, `bmatrix`, `Bmatrix`, `vmatrix`, `Vmatrix`, `cases`, `aligned`, `align*`, `split`, `gathered`, `gather*`, `array` with `l`/`c`/`r`/`|` columns
- `\overbrace` / `\underbrace` with stacked labels
- `\stackrel`, `\boxed` / `\fbox`
- Colors: `\color`, `\textcolor` (xcolor names or `#RGB` / `#RRGGBB`)
- Macros: `\newcommand`, `\renewcommand`, `\providecommand`, `\def` with up to 9 parameters; expansions live in a caller-owned text pool

## Font and sizing

- The math face is New Computer Modern Math, with Latin Modern Math and STIX Two Math fallbacks via fontconfig (`:lang=und-zmth`).
- Inline math matches the surrounding text size; display math uses the surrounding size (`\displaystyle` changes fractions/limits/spacing, not glyph size).
- Math is scaled so the math face's x-height matches the text face's, like MathJax's `matchFontHeight` (≈1.24× with Noto Sans).
- Display math is centered; a display expression wider than the column overflows rather than scrolling.

## Errors

Math never crashes on bad input:

- A refused expression renders its TeX source in the caution (`fg_danger`) color.
- When the caret is inside the refused expression's source, the status line shows:
  - `E: math parse error (showing the TeX source)`
  - `E: math expression too complex (showing the TeX source)`
- A refused expression is not a hint target.

## Text positions, copy, and search

Each math expression is an atomic inline box. Its glyphs and rules are drawn as a marker text after the paragraph; the paragraph itself holds a U+FFFC placeholder. Search, caret, and selection see the placeholder, not the TeX; `y` drops the placeholder, so copying a formula gives nothing.

## Limits and tests

- All math allocations and parser arrays are bounded by `limits.math_*` (`math_nodes_max`, `math_items_max`, `math_text_bytes_max`, etc.).
- Box-tree snapshots live in `tests/math/*.tex` → `.box.txt`; `zig build math-dump` prints them.
- `tests/fixtures/math.md` provides the golden gallery; parser fuzzing checks bad input never crashes.
- The M7 MathJax reference renders our parser's exact spans through pinned MathJax 4.1.3 for pixel comparison (`gh-compare math`).
