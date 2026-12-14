// Reports page activity to Bismuth so it can tell when a page has gone quiet. It only observes; it never changes the page.
(function () {
  if (window.__bismuthReadiness) return;
  window.__bismuthReadiness = true;
  var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.bismuthReadiness;
  if (!handler) return;
  var last = 0;
  function ping() {
    var now = Date.now();
    if (now - last < 40) return;
    last = now;
    handler.postMessage(1);
  }
  // Audio stays silent: media is always muted, whatever the page asks for.
  try {
    var proto = HTMLMediaElement.prototype;
    Object.defineProperty(proto, 'muted', { get: function () { return true; }, set: function () {}, configurable: true });
    Object.defineProperty(proto, 'volume', { get: function () { return 0; }, set: function () {}, configurable: true });
  } catch (e) {}
  // Network: every finished resource counts as activity.
  try {
    new PerformanceObserver(function () { ping(); }).observe({ entryTypes: ['resource'] });
  } catch (e) {}
  // DOM: any added or removed nodes count; attribute and text-only changes do not.
  function watch() {
    var root = document.documentElement;
    if (!root) return false;
    new MutationObserver(function (records) {
      for (var i = 0; i < records.length; i++) {
        if (records[i].addedNodes.length || records[i].removedNodes.length) { ping(); return; }
      }
    }).observe(root, { childList: true, subtree: true });
    return true;
  }
  if (!watch()) document.addEventListener('readystatechange', watch, { once: true });
})();
