// Dev-only (never shipped), injected by tools/gh-reference.sh --mathjax: typeset the page's
// <math-renderer> placeholders with MathJax (SVG output), so the reference shows real math.
// The placeholder text is NOT the TeX source (the GitHub API Markdown-unescapes it: `\\` -> `\`,
// `\,` -> `,`), so window.MDR_MATH_SPANS — tools/math_spans.zig's JSON, in document order — is the
// source of truth. A count mismatch is reported instead of guessing a mapping.
(function () {
  'use strict';
  const spans = window.MDR_MATH_SPANS || [];
  const renderers = Array.from(document.querySelectorAll('math-renderer'));

  function mark(text) {
    document.documentElement.setAttribute('data-mdr-mathjax', text);
    document.title = text;
  }

  if (renderers.length !== spans.length) {
    mark('mismatch: ' + renderers.length + ' placeholders, ' + spans.length + ' spans');
    return;
  }
  if (renderers.length === 0) {
    mark('empty');
    return;
  }

  (function wait() {
    if (!window.MathJax || !MathJax.startup) return setTimeout(wait, 10);
    MathJax.startup.promise.then(async function () {
      // `typeset: false` also skips MathJax's own stylesheet: without it a display container is
      // an inline element (left-aligned, no margins) even though it carries display="true".
      if (MathJax.svgStylesheet) document.head.appendChild(MathJax.svgStylesheet());
      let failed = 0;
      // Sequential and promise-based: MathJax 4 loads TeX extensions and font data on demand.
      for (let index = 0; index < renderers.length; index += 1) {
        const element = renderers[index];
        const span = spans[index];
        try {
          const node = await MathJax.tex2svgPromise(span.tex, { display: span.display });
          element.replaceChildren(node);
          element.style.display = span.display ? 'block' : 'inline-block';
        } catch (error) {
          failed += 1;
          element.textContent = span.tex;
          element.title = String(error);
        }
      }
      mark('spans: ' + (renderers.length - failed) + '/' + renderers.length);
    }).catch(function (error) {
      mark('startup failed: ' + error);
    });
  })();
})();
