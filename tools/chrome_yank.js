// Dev-only, injected by tools/chrome-yank.sh into a tools/gh-reference.sh page: selects all of the
// `.markdown-body` and prints `getSelection().toString()` as base64 of its UTF-8 bytes (the DOM
// dump escapes text; base64 survives it), the reference for `y` (src/layout/yank.zig).
(function () {
  const range = document.createRange();
  range.selectNodeContents(document.querySelector('.markdown-body'));
  const selection = window.getSelection();
  selection.removeAllRanges();
  selection.addRange(range);
  const bytes = new TextEncoder().encode(selection.toString());
  let binary = '';
  for (const b of bytes) binary += String.fromCharCode(b);
  const pre = document.createElement('pre');
  pre.id = 'out';
  pre.textContent = btoa(binary);
  document.body.appendChild(pre);
})();
