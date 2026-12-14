// Reads the page: readable text, headings and numbered-link candidates. It never changes the page.
// Evaluated as `(<this file>)(mode)`: "full" runs Readability on a clone, "links" returns only the links.
(function (mode) {
  var BLOCKS = /^(P|DIV|LI|UL|OL|PRE|BLOCKQUOTE|H[1-6]|TR|TABLE|SECTION|ARTICLE|ASIDE|FIGURE|FIGCAPTION|HEADER|FOOTER|MAIN|DD|DT|DL|HR|BR)$/;

  function clean(s) { return (s || '').replace(/\s+/g, ' ').trim(); }

  function withoutFragment(url) { var i = url.indexOf('#'); return i < 0 ? url : url.slice(0, i); }

  function links() {
    var out = [], seen = {};
    var here = withoutFragment(location.href);
    var anchors = document.querySelectorAll('a[href]');
    for (var i = 0; i < anchors.length && out.length < 100; i++) {
      var a = anchors[i], url = a.href;
      if (!/^https?:/i.test(url)) continue;
      var base = withoutFragment(url);
      // A link back to this page with a fragment only jumps within it.
      if (base !== url && base === here) continue;
      if (seen[base]) continue;
      var img = a.querySelector('img[alt]');
      var text = clean(a.textContent) || clean(a.getAttribute('aria-label')) || clean(a.getAttribute('title')) || clean(img && img.alt);
      if (!text) continue;
      seen[base] = true;
      out.push({ text: text.slice(0, 200), url: url });
    }
    return out;
  }
  if (mode === 'links') return { links: links() };

  // Text with paragraph breaks kept, from a detached element.
  // A clone of the document without what the reader cannot see: hidden attributes and styles are read from the live
  // elements, and the matching elements are removed from the clone only. The live page is never touched.
  function visibleClone() {
    var copy = document.cloneNode(true);
    if (!document.body || !copy.body) return copy;
    var live = document.body.querySelectorAll('*');
    var twin = copy.body.querySelectorAll('*');
    if (live.length !== twin.length) return copy;
    var doomed = [], gone = new Set();
    for (var i = 0; i < live.length; i++) {
      var el = live[i], tag = el.tagName;
      if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'NOSCRIPT' || tag === 'TEMPLATE') continue;
      if (el.parentElement && gone.has(el.parentElement)) { gone.add(el); continue; }
      var style = getComputedStyle(el);
      if (el.hidden || el.getAttribute('aria-hidden') === 'true' || style.display === 'none' || style.visibility === 'hidden') {
        gone.add(el);
        doomed.push(twin[i]);
      }
    }
    for (var j = 0; j < doomed.length; j++) if (doomed[j].parentNode) doomed[j].parentNode.removeChild(doomed[j]);
    return copy;
  }

  function textOf(root) {
    var parts = [];
    (function walk(node) {
      for (var c = node.firstChild; c; c = c.nextSibling) {
        if (c.nodeType === 3) parts.push(c.nodeValue);
        else if (c.nodeType === 1) {
          var tag = c.tagName;
          if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'NOSCRIPT') continue;
          var block = BLOCKS.test(tag);
          if (block) parts.push('\n\n');
          walk(c);
          if (block) parts.push('\n\n');
        }
      }
    })(root);
    return parts.join('').split(/\n\s*\n/).map(clean).filter(Boolean).join('\n\n');
  }

  var title = document.title || '';
  var text = '', headings = [], root = null;
  try {
    var Readability = window.__bismuth && window.__bismuth.Readability;
    var article = Readability && new Readability(visibleClone(), { charThreshold: 50 }).parse();
    if (article && article.content) {
      var holder = document.implementation.createHTMLDocument('').body;
      holder.innerHTML = article.content;
      root = holder;
      text = textOf(holder);
      if (article.title) title = article.title;
    }
  } catch (e) {}
  if (!text && document.body) {
    // Readability alters the clone it parses, so the plain text comes from a fresh one.
    root = visibleClone().body;
    text = textOf(root);
  }
  if (root) {
    var hs = root.querySelectorAll('h1,h2,h3,h4');
    for (var i = 0; i < hs.length && headings.length < 40; i++) {
      var h = clean(hs[i].textContent);
      if (h && headings.indexOf(h) < 0) headings.push(h);
    }
  }
  return { title: clean(title), url: location.href, text: text, headings: headings, links: links() };
})
