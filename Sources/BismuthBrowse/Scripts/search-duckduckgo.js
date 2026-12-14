// DuckDuckGo html results. Selectors: .result (skipping .result--ad), a.result__a, .result__snippet.
// Links look like //duckduckgo.com/l/?uddg=<encoded target>&rut=...; the target is decoded here.
(function () {
  function target(href) {
    try {
      var u = new URL(href, location.href);
      if (/(^|\.)duckduckgo\.com$/.test(u.hostname) && u.pathname === '/l/' && u.searchParams.get('uddg')) return u.searchParams.get('uddg');
      return u.href;
    } catch (e) { return ''; }
  }
  var out = [];
  var items = document.querySelectorAll('.result');
  for (var i = 0; i < items.length && out.length < 10; i++) {
    var item = items[i];
    if (item.classList.contains('result--ad')) continue;
    var a = item.querySelector('a.result__a');
    if (!a) continue;
    var url = target(a.getAttribute('href'));
    if (!/^https?:/i.test(url)) continue;
    var snip = item.querySelector('.result__snippet');
    out.push({ title: (a.textContent || '').replace(/\s+/g, ' ').trim(), url: url, snippet: snip ? snip.textContent.replace(/\s+/g, ' ').trim() : '' });
  }
  return out;
})()
