// Says whether the page is a wall instead of content: "captcha", "login required", "consent wall" or null.
// The checks are deliberately conservative. A wall page has little text of its own, so a captcha or login form
// inside a long article (a comment form, a newsletter box) never counts.
(function () {
  var body = document.body;
  if (!body) return null;
  var textLength = (body.innerText || '').trim().length;
  var short = textLength < 1500;

  function visible(el) {
    var r = el.getBoundingClientRect();
    if (r.width === 0 || r.height === 0) return false;
    var s = getComputedStyle(el);
    return s.visibility !== 'hidden' && s.display !== 'none';
  }

  // A captcha widget or a challenge page.
  var widget = document.querySelector(
    'iframe[src*="recaptcha"], iframe[src*="hcaptcha"], iframe[src*="challenges.cloudflare.com"], iframe[src*="turnstile"],' +
    '.g-recaptcha, .h-captcha, .cf-turnstile, #cf-challenge-running, #challenge-form, #challenge-error-text');
  var challengeTitle = /^(just a moment|attention required|access denied|verify you are human|are you a robot|security check|robot check)/i.test((document.title || '').trim());
  if (short && (widget || challengeTitle)) return 'captcha';

  // A login form: a visible password field on a page with little else.
  var password = document.querySelector('input[type="password"]');
  if (short && password && visible(password)) return 'login required';

  // A consent overlay: a fixed element covering most of the viewport that talks about cookies or consent.
  var layers = document.querySelectorAll('div, section, aside, dialog, form');
  for (var i = 0; i < layers.length && i < 4000; i++) {
    var el = layers[i];
    var style = getComputedStyle(el);
    if (style.position !== 'fixed' && style.position !== 'sticky') continue;
    var r = el.getBoundingClientRect();
    if (r.width < innerWidth * 0.8 || r.height < innerHeight * 0.6) continue;
    if (style.visibility === 'hidden' || style.display === 'none') continue;
    if (/cookie|consent|gdpr|privacy/i.test(el.innerText || '') && /accept|agree|allow|reject/i.test(el.innerText || '')) return 'consent wall';
  }
  return null;
})()
