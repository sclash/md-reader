// Dev-only, injected by tools/chrome-boxes.sh into a tools/gh-reference.sh page: dumps every block
// box of the `.markdown-body` and each block's text lines, in physical px (CSS px × devicePixelRatio)
// at 1/64 px precision, Blink's LayoutUnit. A line is the union of the text rectangles that share it
// (each rectangle is a text fragment's content area: its font's ascent + descent, not the line box).
// Text inside nested blocks belongs to them, not to the enclosing block.
(function () {
  const dpr = window.devicePixelRatio;
  const px = (v) => String(Math.round(v * dpr * 64) / 64);
  // The page width in physical px (`#width=900`): headless windows come out a few px off the
  // requested size, so the body is sized instead. Below 768 CSS px the narrow padding still
  // follows the window, so keep the window and the width on the same side of that.
  const width = Number(new URLSearchParams(location.hash.slice(1)).get('width'));
  if (width > 0) document.body.style.width = `${width / dpr}px`;
  const blocks = new Set(['P', 'H1', 'H2', 'H3', 'H4', 'H5', 'H6', 'HR', 'BLOCKQUOTE', 'UL', 'OL', 'LI', 'PRE',
    'TABLE', 'THEAD', 'TBODY', 'TR', 'TD', 'TH', 'DIV', 'SECTION', 'DETAILS', 'SUMMARY', 'DL', 'DT', 'DD']);
  const out = [`dpr ${dpr} width ${px(document.body.getBoundingClientRect().width)}`];

  function textLines(el) {
    const rects = [];
    const walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      let parent = node.parentElement;
      while (parent !== el && !blocks.has(parent.tagName)) parent = parent.parentElement;
      if (parent !== el) continue;
      const range = document.createRange();
      range.selectNodeContents(node);
      for (const r of range.getClientRects()) if (r.width > 0) rects.push(r);
    }
    rects.sort((a, b) => a.top - b.top || a.left - b.left);
    const lines = [];
    for (const r of rects) {
      const line = lines[lines.length - 1];
      if (line && r.top < line.bottom - 0.5) {
        line.top = Math.min(line.top, r.top);
        line.bottom = Math.max(line.bottom, r.bottom);
        line.left = Math.min(line.left, r.left);
        line.right = Math.max(line.right, r.right);
      } else {
        lines.push({ top: r.top, bottom: r.bottom, left: r.left, right: r.right });
      }
    }
    return lines;
  }

  // Inline elements that draw something of their own (a background, a decoration, a shift or a
  // size, an alert's octicon `svg`): one entry per fragment (`getClientRects`: per line, border
  // box), in document order.
  const inlines = new Set(['CODE', 'A', 'DEL', 'SUP', 'SUB', 'KBD', 'G-EMOJI', 'INPUT', 'svg']);

  function inlineBoxes(el) {
    const found = [];
    const walker = document.createTreeWalker(el, NodeFilter.SHOW_ELEMENT);
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      if (!inlines.has(node.tagName)) continue;
      let parent = node.parentElement;
      while (parent !== el && !blocks.has(parent.tagName)) parent = parent.parentElement;
      if (parent !== el) continue;
      // A footnote reference's `::before`/`::after` brackets come back as rects of their own:
      // touching rects on the same line are one fragment.
      let last = null;
      for (const r of node.getClientRects()) {
        if (last && r.top === last.top && r.height === last.height && Math.abs(r.left - last.right) < 1 / 128) {
          last.right = r.right;
          continue;
        }
        last = { tag: node.tagName.toLowerCase(), top: r.top, height: r.height, left: r.left, right: r.right };
        found.push(last);
      }
    }
    return found;
  }

  // Wrappers our IR has no block for: GitHub's `markdown-accessiblity-table` (sic; a block as wide
  // as its container around each `table`) and a table's `thead`/`tbody`. Their children are dumped
  // as theirs' parent's; the table's own box (shrink-wrapped, the scroll container) stays.
  const transparent = new Set(['MARKDOWN-ACCESSIBLITY-TABLE', 'THEAD', 'TBODY']);

  function walk(el, depth) {
    for (const child of el.children) {
      if (transparent.has(child.tagName)) {
        walk(child, depth);
        continue;
      }
      if (!blocks.has(child.tagName) || child.classList.contains('sr-only')) continue;
      const r = child.getBoundingClientRect();
      const pad = '  '.repeat(depth);
      out.push(`${pad}${child.tagName.toLowerCase()} y=${px(r.top)} x=${px(r.left)} w=${px(r.width)} h=${px(r.height)}`);
      for (const l of textLines(child)) {
        out.push(`${pad}  line y=${px(l.top)} h=${px(l.bottom - l.top)} x=${px(l.left)} w=${px(l.right - l.left)}`);
      }
      if (child.tagName !== 'PRE') {
        for (const b of inlineBoxes(child)) {
          out.push(`${pad}  ${b.tag} y=${px(b.top)} h=${px(b.height)} x=${px(b.left)} w=${px(b.right - b.left)}`);
        }
      }
      walk(child, depth + 1);
    }
  }

  walk(document.querySelector('.markdown-body'), 0);
  const pre = document.createElement('pre');
  pre.id = 'out';
  pre.textContent = out.join('\n');
  document.body.appendChild(pre);
})();
