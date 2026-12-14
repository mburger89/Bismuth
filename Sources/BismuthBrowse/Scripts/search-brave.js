// Brave Search results. Selectors: #results .snippet[data-type="web"], its first http(s) link, .title or
// .snippet-title for the title, .snippet-description or .content for the snippet.
(function () {
  var out = [];
  var items = document.querySelectorAll('#results .snippet[data-type="web"], .snippet[data-type="web"]');
  var seen = {};
  for (var i = 0; i < items.length && out.length < 10; i++) {
    var item = items[i];
    var a = item.querySelector('a[href^="http"]');
    if (!a || seen[a.href]) continue;
    seen[a.href] = true;
    var t = item.querySelector('.title, .snippet-title') || a;
    var s = item.querySelector('.snippet-description, .content');
    out.push({ title: (t.textContent || '').replace(/\s+/g, ' ').trim(), url: a.href, snippet: s ? s.textContent.replace(/\s+/g, ' ').trim() : '' });
  }
  return out;
})()
