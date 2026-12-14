// Bing results. Selectors: li.b_algo, h2 a, then .b_caption p, .b_lineclamp2 or p for the snippet.
// Tracking links (bing.com/ck/a?...&u=a1<base64url>) are decoded to the target.
(function () {
  function target(href) {
    try {
      var u = new URL(href, location.href);
      var enc = u.searchParams.get('u');
      if (/(^|\.)bing\.com$/.test(u.hostname) && u.pathname.indexOf('/ck/') === 0 && enc && enc.indexOf('a1') === 0) {
        var b = enc.slice(2).replace(/-/g, '+').replace(/_/g, '/');
        while (b.length % 4) b += '=';
        return decodeURIComponent(escape(atob(b)));
      }
      return u.href;
    } catch (e) { return ''; }
  }
  var out = [];
  var items = document.querySelectorAll('li.b_algo');
  for (var i = 0; i < items.length && out.length < 10; i++) {
    var item = items[i];
    var a = item.querySelector('h2 a');
    if (!a) continue;
    var url = target(a.getAttribute('href'));
    if (!/^https?:/i.test(url)) continue;
    var s = item.querySelector('.b_caption p, .b_lineclamp2, p');
    out.push({ title: (a.textContent || '').replace(/\s+/g, ' ').trim(), url: url, snippet: s ? s.textContent.replace(/\s+/g, ' ').trim() : '' });
  }
  return out;
})()
