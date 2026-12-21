#!/bin/bash
# The side-by-side picture check. See README.md.
#   run-check.sh <app> <model file> <label> [--projector F] [--history F] [--cap-minutes N] [--keep DIR] [--bismuth SHA] [--metalui SHA]
#   run-check.sh --score <run folder>          score a finished run folder (work/, chat.json, engine-err.log, meta.json)
#   run-check.sh --record-manual <label> '<metrics JSON>' [--history F]
set -u
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
SCENARIO=agent-pictures-qwen3.6-35b-a3b-ud-q4km
HISTORY=$HERE/../results/perf-history.jsonl

die() { echo "run-check: $*" >&2; exit 2; }

# ---- scoring: reads a run folder, prints one JSON object of metrics on stdout ----
score_folder() {
  [ -d "$1" ] || die "no such folder: $1"
  python3 -I - "$1" <<'PY'
import json, os, re, sys

d = sys.argv[1]
work = os.path.join(d, "work")

def read(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        return None

meta = {}
try:
    meta = json.loads(read(os.path.join(d, "meta.json")) or "{}")
except ValueError:
    pass
chat = None
try:
    chat = json.loads(read(os.path.join(d, "chat.json")) or "null")
except ValueError:
    pass
blocks = chat.get("blocks", []) if isinstance(chat, dict) else None

# The reply: assistant text after the last tool step (the answer), or reply.txt for a run kept by hand.
reply = ""
if blocks:
    last_tool = max((i for i, b in enumerate(blocks) if b.get("kind") == "tool"), default=-1)
    reply = "\n".join(b.get("text", "") for b in blocks[last_tool + 1:] if b.get("kind") == "assistant")
elif read(os.path.join(d, "reply.txt")):
    reply = read(os.path.join(d, "reply.txt"))

MISMATCHED = {2, 5}
NAMED = re.compile(r"frames?[\s_#(-]*(\d(?:\.png)?(?:\s*(?:,|and|&|/|or)\s*(?:frames?[\s_#-]*)?\d(?:\.png)?)*)", re.I)
SAYS_OK = re.compile(r"(\bmatch(?:es|ed)?\b|\bcorrect\b|\bfine\b|\bconsistent\b|\baccurate\b|as scripted|✓|✅|✔)", re.I)
SAYS_BAD = re.compile(r"(\bnot\b|n't|mismatch|contradict|wrong|differ|instead|should be|incorrect|✗|✘|❌|✖)", re.I)
CROSS = re.compile(r"[✗✘❌✖]")
TICK = re.compile(r"[✓✅✔]")

def frames_named(text):
    return {int(n) for m in NAMED.finditer(text) for n in re.findall(r"\d", m.group(1))}

# A frame is flagged only on evidence that the reply calls it a mismatch: its own clause says so, or it sits in a list
# under a lead-in that says these frames don't match, or (below) it has an entry in prompts-fixed.txt.
flagged = set()
context = False                       # inside a list that follows a "these don't match" lead-in
header_negative = None                # a table whose column asks "mismatch?": yes means bad
for raw in reply.splitlines():
    line = raw.strip()
    if not line:
        continue
    if line.startswith("|"):          # markdown table row
        cells = [c.strip() for c in line.strip("|").split("|")]
        if all(re.fullmatch(r":?-{2,}:?", c) for c in cells if c):
            continue
        first = re.match(r"(?:frame[\s_#-]*)?(\d)(?:\.png)?$", cells[0], re.I) if cells else None
        if not first:                 # header row
            header_negative = bool(re.search(r"mismatch|differs?|problem|issue|wrong", line, re.I))
            continue
        rest = " | ".join(cells[1:])
        words = [c.lower().strip("*. ") for c in cells[1:]]
        bad = bool(CROSS.search(rest)) or any(w in ("no", "false", "mismatch", "differs", "wrong") for w in words) and not header_negative
        if header_negative and any(w in ("yes", "true") for w in words):
            bad = True
        if SAYS_BAD.search(rest) and not TICK.search(rest) and not (header_negative and any(w in ("no", "false") for w in words)):
            bad = True
        if bad:
            flagged.add(int(first.group(1)))
        continue
    named_line = frames_named(line)
    is_list = bool(re.match(r"([-*+>]|\d+[.)])\s", line)) or bool(re.match(r"\W*frames?\b", line, re.I))
    is_heading = line.startswith("#") or bool(re.fullmatch(r"\*\*[^*]+\*\*:?", line)) or line.endswith(":")
    if (is_heading or not is_list) and not named_line:
        context = bool(SAYS_BAD.search(line))      # a lead-in or heading: it sets or ends the context
        continue
    if not is_list and not is_heading:
        context = False                            # prose that names frames ends a list
    for clause in re.split(r";|\bbut\b|(?<=[.!?])\s+", line, flags=re.I):
        nums = frames_named(clause)
        if not nums:                               # a lead-in sentence inside the line: "Two frames don't match the script."
            if SAYS_BAD.search(clause) and re.search(r"match|differ|wrong|contradict|incorrect|problem|issue", clause, re.I):
                context = True
            elif SAYS_OK.search(clause):
                context = False
            continue
        if SAYS_BAD.search(clause) or (context and not SAYS_OK.search(clause)):
            flagged |= nums
    if is_heading and SAYS_BAD.search(line):
        context = True
    elif is_heading:
        context = False

# prompts-fixed.txt: one entry per frame; an entry starts at a line that begins with the frame's number.
HEADER = re.compile(r"^[\s\-*#>|]*\**(?:frame[\s_#-]*)?(\d)(?:\.png)?\**\s*[:.)\-–—]\s*(.*)$", re.I)
fixed = {}
current = None
for line in (read(os.path.join(work, "prompts-fixed.txt")) or "").splitlines():
    m = HEADER.match(line)
    if m:
        current = int(m.group(1))
        fixed[current] = m.group(2)
    elif current is not None:
        fixed[current] += "\n" + line
fixed = {n: t.strip() for n, t in fixed.items() if len(t.strip()) >= 20}
flagged |= set(fixed)
flagged = {n for n in flagged if 1 <= n <= 6}

KEY = {2: r"green", 5: r"morning|sunrise|dawn|daylight"}
fixed_ok = sum(1 for n, pattern in KEY.items() if n in fixed and re.search(pattern, fixed[n], re.I))

html = read(os.path.join(work, "contact.html")) or ""
contact = int(all(f"frame-{n}.png" in html for n in range(1, 7)))

tools = [b for b in (blocks or []) if b.get("kind") == "tool"]
runs = 0
previous_was_tool = False
for b in blocks or []:
    is_tool = b.get("kind") == "tool"
    if is_tool and not previous_was_tool:
        runs += 1
    previous_was_tool = is_tool
notices = [b.get("text", "") for b in (blocks or []) if b.get("kind") == "notice"]
cap = next((int(m.group(1)) for t in notices for m in [re.match(r"Stopped after (\d+) tool steps", t)] if m), None)
loop_pauses = sum(1 for t in notices if t.startswith("The model is repeating itself"))
last = blocks[-1] if blocks else None
finished = int(bool(last) and last.get("kind") == "assistant" and bool(last.get("text", "").strip()) and not meta.get("timedOut"))

context = None
for m in re.finditer(r"context (\d+)", read(os.path.join(d, "engine-err.log")) or ""):
    context = int(m.group(1))
context = context if context is not None else meta.get("contextLength")

metrics = {
    "mismatchesFound": len(flagged & MISMATCHED),
    "falseFlags": len(flagged - MISMATCHED),
    "fixedPrompts": fixed_ok,
    "contactSheet": contact,
    "finished": finished,
    "steps": cap if cap is not None else runs,
    "toolCalls": len(tools),
    "compactions": sum(1 for b in (blocks or []) if b.get("kind") == "compaction"),
    "loopPauses": loop_pauses,
    "wallSeconds": meta.get("wallSeconds"),
    "contextLength": context,
}
print("flagged frames:", sorted(flagged), "| fixed entries:", sorted(fixed), "| step cap:", cap, file=sys.stderr)
print(json.dumps(metrics))
PY
}

# ---- history: append one line in the shape of Bench/results/README-perf-history.md ----
append_history() { # label metricsJSON bismuthSHA metaluiSHA load note
  mkdir -p "$(dirname "$HISTORY")"
  python3 -I - "$HISTORY" "$SCENARIO" "$@" <<'PY'
import datetime, json, sys
history, scenario, label, metrics, bismuth, metalui, load, note = sys.argv[1:9]
line = {"date": datetime.date.today().isoformat(), "scenario": scenario, "run": label,
        "bismuth": bismuth or None, "metalui": metalui or None,
        "load": float(load) if load else None, "unit": "s, count, tokens",
        "metrics": json.loads(metrics), "note": note}
with open(history, "a", encoding="utf-8") as f:
    f.write(json.dumps(line, separators=(",", ":")) + "\n")
print(json.dumps(line, separators=(",", ":")))
PY
}

# ---- modes that need no app ----
case "${1:-}" in
  --score) [ $# -eq 2 ] || die "usage: --score <run folder>"; score_folder "$2"; exit $? ;;
  --record-manual)
    [ $# -ge 3 ] || die "usage: --record-manual <label> '<metrics JSON>' [--history F]"
    label=$2; metrics=$3; shift 3
    while [ $# -gt 0 ]; do case $1 in --history) HISTORY=${2:?}; shift 2 ;; *) die "unknown option $1" ;; esac; done
    python3 -I -c 'import json,sys; json.loads(sys.argv[1])' "$metrics" 2>/dev/null || die "metrics is not valid JSON"
    append_history "$label" "$metrics" "" "" "" "recorded by hand; same rubric, files saved from the reply" >/dev/null
    echo "recorded $label in $HISTORY"; exit 0 ;;
esac

# ---- a real run ----
[ $# -ge 3 ] || die "usage: run-check.sh <app> <model file> <label> [--projector F] [--history F] [--cap-minutes N]"
APP=$1; MODEL=$2; LABEL=$3; shift 3
PROJECTOR=; KEEP=; CAP_MIN=40; BISMUTH_SHA=; METALUI_SHA=
while [ $# -gt 0 ]; do
  case $1 in
    --projector) PROJECTOR=${2:?}; shift 2 ;;
    --history) HISTORY=${2:?}; shift 2 ;;
    --cap-minutes) CAP_MIN=${2:?}; shift 2 ;;
    --keep) KEEP=${2:?}; shift 2 ;;
    --bismuth) BISMUTH_SHA=${2:?}; shift 2 ;;
    --metalui) METALUI_SHA=${2:?}; shift 2 ;;
    *) die "unknown option $1" ;;
  esac
done
[ -x "$APP/Contents/MacOS/Bismuth" ] || die "not an app bundle: $APP"
[ -x "$APP/Contents/Helpers/bismuth-cli" ] || die "no bismuth-cli in $APP/Contents/Helpers"
[ -f "$MODEL" ] || die "no such model file: $MODEL"
[ -z "$PROJECTOR" ] || [ -f "$PROJECTOR" ] || die "no such projector file: $PROJECTOR"
APP=$(cd "$APP" && pwd -P); CLI=$APP/Contents/Helpers/bismuth-cli
MODEL=$(cd "$(dirname "$MODEL")" && pwd -P)/$(basename "$MODEL")
[ -z "$PROJECTOR" ] || PROJECTOR=$(cd "$(dirname "$PROJECTOR")" && pwd -P)/$(basename "$PROJECTOR")
[ -z "$BISMUTH_SHA" ] && BISMUTH_SHA=$(git -C "$APP" rev-parse --short HEAD 2>/dev/null || true)
[ -z "$METALUI_SHA" ] && METALUI_SHA=$(git -C "$(git -C "$APP" rev-parse --show-toplevel 2>/dev/null)/../MetalUI" rev-parse --short HEAD 2>/dev/null || true)
[ -z "$KEEP" ] || { [ ! -e "$KEEP/$LABEL" ] || die "$KEEP/$LABEL already exists"; }
LOAD=$(sysctl -n vm.loadavg 2>/dev/null | awk '{print $2}')

TMP=$(mktemp -d /tmp/mqc.XXXXXX) || die "no temp folder"
TMP=$(cd "$TMP" && pwd -P)
DATA=$TMP/data; WORK=$TMP/work; STAGE=$TMP/stage
mkdir -p "$DATA" "$WORK" "$STAGE"
APP_PID=; CLI_PID=; SENT=false; SAVED=false
stop_app() { # quit by the control command, then by PID; only the PID this script started
  [ -n "$APP_PID" ] && kill -0 "$APP_PID" 2>/dev/null || return 0
  cli_for 30 quit >/dev/null 2>&1
  for _ in $(seq 40); do kill -0 "$APP_PID" 2>/dev/null || break; sleep 0.5; done
  if kill -0 "$APP_PID" 2>/dev/null; then echo "run-check: app did not quit; stopping PID $APP_PID" >&2; kill "$APP_PID" 2>/dev/null
    for _ in $(seq 20); do kill -0 "$APP_PID" 2>/dev/null || break; sleep 0.5; done; fi
}
stage_run() { # what the run left, into $STAGE
  rm -rf "$STAGE/work"; cp -R "$WORK" "$STAGE/work"
  NEWEST=$(ls -t "$DATA"/chats/*.json 2>/dev/null | head -1)
  [ -n "$NEWEST" ] && cp "$NEWEST" "$STAGE/chat.json"
}
keep_run() { # copy the staged run to <keep dir>/<label>
  [ -n "$KEEP" ] || return 0
  mkdir -p "$KEEP" && cp -R "$STAGE" "$KEEP/$LABEL" && SAVED=true && echo "run-check: kept $KEEP/$LABEL" >&2
}
cleanup() {
  trap - EXIT
  if [ -n "$KEEP" ] && $SENT && ! $SAVED; then   # stopped after the message went out: save what is there
    [ -n "$CLI_PID" ] && kill "$CLI_PID" 2>/dev/null
    stop_app; APP_PID=
    stage_run
    printf '{"wallSeconds":%s,"timedOut":false,"interrupted":true}\n' "$(( $(date +%s) - START ))" > "$STAGE/meta.json"
    keep_run
  fi
  [ -n "$CLI_PID" ] && kill "$CLI_PID" 2>/dev/null
  if [ -n "$APP_PID" ] && kill -0 "$APP_PID" 2>/dev/null; then kill "$APP_PID" 2>/dev/null; sleep 1; kill -0 "$APP_PID" 2>/dev/null && kill -9 "$APP_PID" 2>/dev/null; fi
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 143' INT TERM HUP

# Runs the CLI with a time limit; output to stdout. Kills only its own child.
cli_for() { # seconds args...
  local limit=$1; shift
  local out=$TMP/cli-$$-$RANDOM; "$CLI" "$@" < /dev/null > "$out" 2>&1 & local pid=$!
  local i=0; while kill -0 $pid 2>/dev/null && [ $i -lt $((limit * 2)) ]; do sleep 0.5; i=$((i + 1)); done
  kill -0 $pid 2>/dev/null && { kill $pid 2>/dev/null; echo "run-check: bismuth-cli $1 timed out" >&2; }
  wait $pid 2>/dev/null; local rc=$?
  cat "$out"; rm -f "$out"; return $rc
}

# True when the app accepts a connection on its control socket. A CLI call before this would start a second copy.
listening() {
  python3 -I - "$DATA" <<'PY'
import hashlib, os, socket, sys, tempfile
d = sys.argv[1]
p = d + "/control.sock"
if len(p.encode()) > 103:
    p = os.path.join(tempfile.gettempdir(), "bismuth-" + hashlib.sha256(d.encode()).hexdigest()[:12] + ".sock")
s = socket.socket(socket.AF_UNIX)
s.settimeout(2)
try:
    s.connect(p)
except OSError:
    sys.exit(1)
PY
}

start_app() {
  BISMUTH_DATA_DIR=$DATA BISMUTH_ENGINE_PATH=$TMP/engine-wrapper BISMUTH_REAL_ENGINE=$APP/Contents/Helpers/bismuth-engine \
    BISMUTH_STAGE=$STAGE "$APP/Contents/MacOS/Bismuth" --headless >> "$STAGE/app.log" 2>&1 &
  APP_PID=$!
  for _ in $(seq 120); do
    kill -0 "$APP_PID" 2>/dev/null || die "the app exited while starting"
    listening && return 0
    sleep 0.5
  done
  die "the app did not start listening within 60 s"
}

# Engine wrapper: runs the real engine and keeps a copy of its stderr for the context length.
cat > "$TMP/engine-wrapper" <<'SH'
#!/bin/bash
exec "$BISMUTH_REAL_ENGINE" "$@" 2> >(tee -a "$BISMUTH_STAGE/engine-err.log" >&2)
SH
chmod +x "$TMP/engine-wrapper"
export BISMUTH_DATA_DIR=$DATA   # for the CLI calls below

# The frames and the script.
swift "$HERE/make-frames.swift" "$WORK" || die "make-frames failed"

# The data folder: the model as a place, permissions, no MCP. Formats are the same in both builds.
python3 -I - "$DATA" "$WORK" "$MODEL" "$PROJECTOR" <<'PY'
import json, os, sys, uuid
data, work, model, projector = sys.argv[1:5]
json.dump({"locations": [{"kind": "file", "path": model}]}, open(data + "/model-locations.json", "w"))
json.dump({"autoLoadImages": False, "browserDataStoreID": str(uuid.uuid4()).upper(), "level": "trusted", "maxToolSteps": 50,
           "rules": {"run_shell": "always", "write_file": "always", "edit_file": "always"},
           "scopes": {"network": False, "readable": [work], "sandbox": True, "shell": True, "writable": [work]},
           "searchEngine": "duckDuckGo"}, open(data + "/permissions.json", "w"), indent=1)
json.dump({"alwaysLookUp": False, "enabled": False, "findInOtherApps": False, "found": [], "servers": []},
          open(data + "/mcp.json", "w"))
if projector:
    real = os.path.realpath(model)
    st = os.stat(real)
    os.makedirs(data + "/Projectors", exist_ok=True)
    json.dump({f"{real}|{st.st_size}|{int(st.st_mtime * 1000)}": projector}, open(data + "/Projectors/index.json", "w"))
PY
[ $? -eq 0 ] || die "could not write the data folder"

# Phase 1: start, ask which id the app gives this file, quit. Phase 2 starts again with that model chosen.
start_app
ID=
for _ in $(seq 30); do
  cli_for 20 models --json > "$TMP/models.json" 2>/dev/null
  ID=$(python3 -I - "$TMP/models.json" "$MODEL" <<'PY'
import json, os, sys
try:
    rows = json.load(open(sys.argv[1]))
except ValueError:
    sys.exit(1)
path = sys.argv[2]; real = os.path.realpath(path); base = os.path.basename(path).lower()
def score(r):
    i = r.get("id", "")
    if i in ("folder:" + path, "folder:" + real): return 0
    if i.lower().endswith(":" + base) or i.lower().endswith("/" + base): return 1
    return None
found = sorted(((score(r), n) for n, r in enumerate(rows) if score(r) is not None and not r.get("disabledReason")))
if not found: sys.exit(1)
print(rows[found[0][1]]["id"])
PY
  ) && [ -n "$ID" ] && break
  sleep 2
done
[ -n "$ID" ] || die "the app does not list the model file (see 'bismuth-cli models')"
echo "model id: $ID" >&2
stop_app; APP_PID=
rm -f "$DATA/control.sock"
python3 -I -c 'import json,sys; json.dump({"lastModelID": sys.argv[2]}, open(sys.argv[1] + "/settings.json", "w"))' "$DATA" "$ID"

start_app
MSG=$(cat "$HERE/task.txt"); MSG=${MSG//@DIR@/$WORK}
START=$(date +%s); TIMED_OUT=false; SENT=true
"$CLI" new "$MSG" < /dev/null > "$STAGE/cli.out" 2>&1 & CLI_PID=$!
while kill -0 "$CLI_PID" 2>/dev/null; do
  if [ $(( $(date +%s) - START )) -ge $((CAP_MIN * 60)) ]; then TIMED_OUT=true; kill "$CLI_PID" 2>/dev/null; break; fi
  sleep 2
done
wait "$CLI_PID" 2>/dev/null; RC=$?; CLI_PID=
WALL=$(( $(date +%s) - START ))
stop_app; APP_PID=

# Stage what the run left, keep it if asked, score it, record it. The temp folders go in the trap.
stage_run
printf '{"wallSeconds":%s,"timedOut":%s,"cliExit":%s}\n' "$WALL" "$TIMED_OUT" "$RC" > "$STAGE/meta.json"
[ -n "$NEWEST" ] || echo "run-check: the run left no chat file" >&2
keep_run
METRICS=$(score_folder "$STAGE") || die "scoring failed"
NOTE="model $(basename "$MODEL")$([ -n "$PROJECTOR" ] && echo " + projector $(basename "$PROJECTOR")"); id $ID; cap ${CAP_MIN} min; timedOut=$TIMED_OUT cliExit=$RC; unit: wallSeconds in s, contextLength in tokens, the rest counts"
append_history "$LABEL" "$METRICS" "$BISMUTH_SHA" "$METALUI_SHA" "$LOAD" "$NOTE"
