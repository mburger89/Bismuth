// Google results. Selectors: div.g, the link that contains an h3 (a h3), then div[data-sncf], .VwiC3b or
// .lEBKkf for the snippet. /url?q=<target> redirects are decoded.
(function () {
  function target(href) {
    try {
      var u = new URL(href, location.href);
      if (u.pathname === '/url' && (/(^|\.)google\.[a-z.]+$/.test(u.hostname) || u.hostname === location.hostname) && (u.searchParams.get('q') || u.searchParams.get('url'))) return u.searchParams.get('q') || u.searchParams.get('url');
      return u.href;
    } catch (e) { return ''; }
  }
  var out = [];
  var items = document.querySelectorAll('div.g');
  for (var i = 0; i < items.length && out.length < 10; i++) {
    var item = items[i];
    var h = item.querySelector('a h3');
    var a = h && h.closest('a');
    if (!a) continue;
    var url = target(a.getAttribute('href'));
    if (!/^https?:/i.test(url)) continue;
    var s = item.querySelector('div[data-sncf], .VwiC3b, .lEBKkf');
    out.push({ title: (h.textContent || '').replace(/\s+/g, ' ').trim(), url: url, snippet: s ? s.textContent.replace(/\s+/g, ' ').trim() : '' });
  }
  return out;
})()
