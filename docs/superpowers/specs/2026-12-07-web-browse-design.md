# Bismuth: browsing the web (stage 2 addition)

An addition to `2026-12-07-bismuth-design.md`. In stage 2 it replaces the built-in "fetch a web page" tool. The rest
of stage 2 (tool-call parsing, the approval UI, permission levels and rules, reading files, the shell) is as that
design says.

## Intent

The user, in their words: "What I mainly want is to enable the llm to use the internet and get the info for itself.
And later maybe enable it to show you what it found." Taking over the browser is "fine if I can't … but it would be
nice to have the option."

So the local model searches, opens results, reads pages and follows links by itself, in a WebKit browser that
Bismuth runs out of sight. No search API, no key, no setup. The user sees what it did in the chat. Each page it read
comes with a small snapshot, and an "Open in Safari" button lets the user pick up from there. Later, once MetalUI can
host native views, the same browser can be shown as a live pane in Bismuth's window, where the user can watch it and
take over.

## Goals

- Browse-only tools the model calls: search, open a URL, read the current page, follow a link on it, go back.
- They run in a hidden WebKit browser (`WKWebView`) owned by Bismuth. It needs no setup and no permission prompts,
  and has its own cookies, separate from the user's Safari.
- Reading is text: the page's readable content, headings and links, taken from the page by scripts Bismuth runs in
  it. It works with every text-only model in the library.
- Every browse action shows up in the chat as a tool block: what it did, which URL, and for pages it opened or read,
  a small snapshot of the page. Clicking the snapshot shows it larger.
- Every visited page offers "Open in Safari" (the user's default browser), so the user can take over from there.
- The tools sit behind a small browser-surface protocol. Putting the same `WKWebView` on screen later changes no tool.

## Non-goals (for now)

- Acting on pages: clicking buttons, typing into fields, submitting forms. This is the planned next step ("act"),
  decided by the user to come after browse.
- A live, visible browser pane. Later, through MetalUI native-view hosting (MetalUI record 488, in progress).
- The model looking at screenshots (vision). Snapshots are for the user. Image input is a later stage of the main
  design.
- Search APIs (Brave, SearXNG, Tavily and the like).
- Driving Safari or other browsers.
- Getting past captchas or login walls by itself.

## Anti-goals (would make it a failure even if it works)

- The model using the user's logged-in accounts. The hidden browser never shares the user's Safari cookies.
- A page's text steering the model into running other tools unasked (prompt injection), see Safety.
- The chat stuttering or the app getting heavy because of browsing. Before browsing is first used, it costs nothing.
- Browsing the user can't see afterwards. Every navigation is in the chat with its URL.

## Approaches considered

- **Hidden WebKit inside Bismuth (chosen by the user).** Real WebKit, the same engine as Safari, running off screen.
  It needs no setup, keeps its own cookies, and snapshots come free. It cannot get past a captcha or login wall
  alone. The model says so, and the user can open the page in Safari.
- **Safari through Apple Events.** It lets the user watch and take over live, and uses their logins. It needs a
  Safari setting that lets any allowed app run scripts in pages, plus a macOS automation prompt, and the model would
  work inside the user's logged-in browser. Chosen briefly, then dropped when the user said watching and taking over
  is optional.
- **Safari's WebDriver (`safaridriver`).** Locks its window against the user and needs one-time admin setup. No
  advantage over hidden WebKit for this goal.
- **A live WebKit pane in Bismuth's window.** It needs MetalUI native-view hosting (record 488). It's the later
  upgrade of this design, not an alternative to it.
- **A search API.** Ruled out by the user ("I don't think we need an api for this").

## Decided by the user

- A real browser engine, no API.
- Browse only first. Acting on pages comes later.
- The main goal is that the model gets information for itself. Showing what it found and taking over are wanted but
  secondary.
- Hidden WebKit now, with snapshots and "Open in Safari". The live pane comes later through MetalUI hosting.
- MetalUI starts native-view hosting now, for that later pane.

## Calls made by Claude (open to change)

- **How pages are read:** Mozilla's Readability.js (Apache 2.0) is vendored as one JavaScript file and run in the
  page. It gives the article text, and a small extra script gives the headings and a numbered list of the page's
  links.
- **Search:** opens the search engine's results page in the hidden browser. The default engine is DuckDuckGo, and it
  can be changed in Settings. A per-engine script turns the results page into a list of title, URL and snippet. Any
  other engine, or a changed page, falls back to the generic link list.
- **One hidden browser, shared:** one `WKWebView` is created on first use and released after a few minutes idle (the
  builder picks how long). One chat browses at a time. A second chat's browse call waits, and its chat shows
  "Waiting for the browser".
- **Cookies:** a persistent website data store of Bismuth's own (`WKWebsiteDataStore(forIdentifier:)`, macOS 14), so
  cookie-consent choices stick between calls. Settings has a button to clear it.
- **Behaving like a visible browser:** the hidden view gets a normal desktop size (about 1280 × 900 points) and a
  Safari-like user agent. It must not be throttled the way WebKit throttles hidden pages, or JavaScript-heavy pages
  never finish. Keeping it unthrottled while staying invisible (for example inside an off-screen window) is the
  builder's call, proven by a test page that relies on timers and animation frames.
- **Quiet:** audio is muted, media never autoplays, downloads are refused, pop-ups open in the same view, and only
  `http` and `https` URLs are opened. Anything else (`file:`, `javascript:`, custom schemes) is refused.
- **Snapshots:** taken after `open`, `follow` and `back`, and on the first `read` of a page. They are scaled down
  (about 800 px wide, compressed) and saved with the chat under Bismuth's data folder, with a bounded total size per
  chat. Deleting a chat deletes its snapshots. The model never receives them.
- **Blocked pages:** when a captcha, consent wall or login page is detected as well as it can be, the tool returns
  "blocked: <reason>" with the URL. The model can try another result. The tool block shows "Open in Safari". No
  waiting on the user.

### From the builder check (Claude's calls)

- **Build order:** the rest of stage 2 comes first: tool-call parsing, the tool runner, the approval UI, levels and
  rules, the taint rule, and reading files and the shell. Then the browse tools on the hidden WebKit surface.
  Nothing waits on MetalUI.
- **No caching of browse tools.** All five depend on what the browser is showing, so none of them is reused from a
  cache. The main design's repeat-catching cache does not apply to them. When memory arrives (stage 4), anything
  saved from web content keeps a "from the web" origin, and recalling it taints the turn like reading a page.
- **A "turn" for the taint rule** is everything from one user message until the model stops calling tools and
  finishes its reply. Inside a tainted turn, every tool that is not read-only asks, including MCP tools marked safe
  (stage 3) and tools under an "always allow" rule. The prompt says why: "Asking because this reply read web
  content."
- **The fetch tool is gone.** Model downloads and other app code keep their own networking, which is not a tool.
  "Network off" disables the browse tools.

## Tools (browse)

Few and simple, because small local models do better with a small tool set. The exact names and argument shapes are
the builder's call, within this list:

1. **search(query)**: open the results page for the query. Returns up to about 10 results (title, URL, snippet),
   numbered.
2. **open(url)**: navigate to the URL. Returns the title, the final URL after redirects and a short status (loaded,
   blocked, failed, timed out).
3. **read(part?)**: read the current page. Returns the title, URL, the readable text, the headings and the numbered
   links. Long pages are returned in parts within a token budget. `part` asks for the next one.
4. **follow(link number)**: open link number N from the last search or read.
5. **back()**.

All five are read-only, so in Trusted mode they count as "safe" (main design: "built-in read-only tools … are safe by
default"). In Ask-first mode each call asks, as every tool does. With the network scope off, the browse tools are
disabled.

## Behaviour that matters

- **When a page is ready:** navigation has finished (the navigation delegate) and the page has gone quiet (no new
  network activity and no big DOM changes for a short moment), or a timeout is reached (about 15 s). After the
  timeout the tool reads what is there and says that it timed out.
- **Stop:** stopping a reply also stops a page load the model started.
- **Context budget:** each tool result is capped (the builder picks the numbers, sized from the loaded model's
  context length). Text is cut at a paragraph boundary, with a note saying how many parts remain.
- **Off the main thread where possible:** WebKit renders pages in its own processes. Bismuth's side (navigation,
  script calls, snapshot encoding) must not cost the chat frames while a reply streams.

## Safety

- Page text is untrusted. It goes to the model clearly marked as web content, never as instructions.
- **Taint rule:** see the builder-check calls above. Full access is the only exception. It runs everything by
  definition and is clearly shown while on.
- Browse-only means the model cannot submit forms or click buttons. Following a link is a navigation to that link's
  URL. Bismuth's scripts only read the page; they never change it.
- The hidden browser has no access to the user's Safari cookies, passwords or files.

## Platform pieces

- **WebKit:** `WKWebView` with the macOS 14 APIs Bismuth already targets. It needs no entitlement in a Developer
  ID, non-sandboxed app.
- **Later, the live pane:** MetalUI native-view hosting (record 488, five staged PRs). It shows the same `WKWebView`
  in a pane beside the chat, where the user can watch and take over. Not part of stage 2.

## Measured

- No cost while browsing has never been used: idle memory, launch time and frame cost are the same as without the
  feature.
- The chat streams with no frames over budget while a page loads and while `read` extracts a page or a snapshot is
  taken.
- Time per tool (search, open, read) on a few real sites, and the memory of WebKit's processes, recorded in the perf
  history. They are released when the browser goes idle.
- Tests use pages served locally from a test server, never the live internet: a search results fixture, a long
  article, a page that never goes quiet, a page that needs timers and animation frames, a redirect, a captcha-like
  page and a page with an injection attempt. The hands-on pass covers real sites.

## Left to the builder

- Tool names, argument shapes and result formats (within the list above), and the per-result token budgets.
- The injected scripts, how "the page has gone quiet" is detected, and the captcha, consent and login heuristics.
- How the hidden view is kept unthrottled, and when it is released.
- How the tool block shows the snapshot and the larger view, within the app's existing look.
