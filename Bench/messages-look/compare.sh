#!/bin/zsh
# Compares the interface's speed before and after: builds both sides in a temporary folder, runs them back to back
# in a real window over generated chats and a scripted engine, prints one table and deletes the folder.
# It opens a window that takes the keyboard: leave the Mac alone, screen on, while it runs.
# It measures only while its caller holds the lock all heavy jobs share, and with 60 % of memory free (it waits up
# to ten minutes for that):
# SHARED_LOCK_FILE names the file that holds the lock folder's path, and the lock's taker runs this script.
# Every run's numbers are kept in Bench/results/messages-look/<time>/ (ignored by git).
#
#   compare.sh [--quick] [--before <commit>] [--after <commit>]
#   compare.sh --work <folder> --build before|after      (build one side only and keep it)
#   compare.sh --work <folder> --skip-build [--quick]    (run what was built)
#   compare.sh --work <folder> --only before|after       (build and run one side once, to try a change of the tool)
#
# MetalUI (a folder next to the repository, or $METALUI) is taken at its committed HEAD, the same for both sides.
# Nothing is fetched: Sparkle comes from an earlier build's .build folder ($SPARKLE_XCFRAMEWORK).
set -uo pipefail
# Stops at the first failing command, as `set -e` would. `set -e` itself is no use: zsh skips the EXIT trap when it
# stops inside a function, which would leave the temporary folder behind and say nothing.
TRAPZERR() { exit $? }

here=${0:A:h}
root=$(git -C $here rev-parse --show-toplevel)
before=7cfbc79 after=HEAD quick=() work="" build="" skip=0 own=0 only=""
while (( $# )); do
  case $1 in
    --quick) quick=(--quick) ;;
    --before) before=$2; shift ;;
    --after) after=$2; shift ;;
    --work) work=$2; shift ;;
    --build) build=$2; shift ;;
    --skip-build) skip=1 ;;
    --only) only=$2; shift ;;
    *) print -u2 "unknown option $1"; exit 2 ;;
  esac
  shift
done
# Said before anything is made or built.
if [[ $only != after && $build != after ]] && (( ! skip )) && ! git -C $root cat-file -e "$before^{commit}" 2>/dev/null; then
  print -u2 "not building: commit $before is not in this repository; name the earlier side with --before <commit>"
  exit 2
fi
if [[ -z $work ]]; then
  [[ -z $build ]] && (( ! skip )) || { print -u2 "--build and --skip-build need --work"; exit 2 }
  work=$(mktemp -d ${TMPDIR:-/tmp}/bismuth-speed.XXXXXX)
  own=1
fi
mkdir -p $work
work=${work:A}
# Only the folder made above is removed as a whole.
cleanup() { (( ! own )) || rm -rf "${work:?}" }
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

# The lock's owner file carries its taker's process number: it must be this script or one of its callers.
require_lock() {
  local folder="" pid=$$
  [[ -r ${SHARED_LOCK_FILE:-} ]] && folder=$(<$SHARED_LOCK_FILE)
  [[ -n $folder ]] || { print -u2 "not measuring: set SHARED_LOCK_FILE to the file that names the shared lock"; exit 1 }
  while (( pid > 1 )); do
    [[ -e $folder/owner-$pid ]] && return 0
    pid=$(ps -o ppid= -p $pid | tr -d ' ')
  done
  print -u2 "not measuring: the shared lock is not held by the caller of this script"
  exit 1
}

# Gives other work ten minutes to hand memory back.
require_memory() {
  local free tries
  for tries in {0..60}; do
    free=$(memory_pressure -Q | tail -1 | grep -oE '[0-9]+')
    (( free >= 60 )) && return 0
    (( tries < 60 )) || break
    (( tries )) || print -u2 "waiting for memory: $free % is free, 60 % is needed"
    sleep 10
  done
  print -u2 "not measuring: $free % of memory is free after ten minutes, 60 % is needed"
  exit 1
}

prepare_shared() {
  [[ -d $work/Sparkle ]] && return 0
  local metalui=${METALUI:-${root:h}/MetalUI}
  local framework=${SPARKLE_XCFRAMEWORK:-$root/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework}
  [[ -d $framework ]] || { print -u2 "Sparkle.xcframework not found; set SPARKLE_XCFRAMEWORK"; exit 1 }
  mkdir -p $work/MetalUI $work/Sparkle
  git -C $metalui archive HEAD | tar -x -C $work/MetalUI
  git -C $metalui rev-parse --short HEAD > $work/metalui-commit
  cp $here/MetalUIProbe.swift $work/MetalUI/Sources/MetalUI/
  cp -cR $framework $work/Sparkle/Sparkle.xcframework
  cat > $work/Sparkle/Package.swift <<'SWIFT'
// swift-tools-version: 6.1
import PackageDescription
let package = Package(name: "Sparkle", products: [.library(name: "Sparkle", targets: ["Sparkle"])],
                      targets: [.binaryTarget(name: "Sparkle", path: "Sparkle.xcframework")])
SWIFT
}

# The app's interface targets as they were at a commit, with the same harness beside them.
build_side() {
  local side=$1 ref=$2
  local dir=${work:?}/$side
  prepare_shared
  rm -rf "${dir:?}"
  mkdir -p $dir/pkg $dir/bin
  git -C $root rev-parse --short $ref > $dir/commit
  git -C $root archive $ref Sources/BismuthCore Sources/BismuthBrowse Sources/BismuthAgents Sources/BismuthKit \
    Sources/BismuthFakeEngine Packages/BismuthWire | tar -x -C $dir/pkg
  cp -R $here/harness $dir/pkg/Sources/harness
  # What differs between the sides' startups and data: the new look brings its own themes, and saves message times.
  local entry=$(git -C $root show $ref:Sources/Bismuth/main.swift)
  local record=$(git -C $root show $ref:Packages/BismuthWire/Sources/BismuthWire/ChatRecord.swift)
  local themes="" times=false
  print -r -- "MetalUI's default themes" > $dir/themes
  if [[ $entry == *bismuthLight* ]]; then
    themes=$'    app.lightTheme = .bismuthLight\n    app.darkTheme = .bismuthDark'
    print -r -- "Bismuth's themes" > $dir/themes
  fi
  [[ $record == *thinkingSeconds* ]] && times=true
  cat > $dir/pkg/Sources/harness/Side.swift <<SWIFT
// Written by compare.sh for this side.
import BismuthKit
import MetalUI

let sideHasMessageTimes = $times

@MainActor func applyLook(_ app: App) {
$themes
}
SWIFT
  cat > $dir/pkg/Package.swift <<SWIFT
// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "Bismuth",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(name: "MetalUI", path: "$work/MetalUI"),
        .package(name: "BismuthWire", path: "Packages/BismuthWire"),
        .package(name: "Sparkle", path: "$work/Sparkle"),
    ],
    targets: [
        .target(name: "BismuthCore", dependencies: [.product(name: "BismuthWire", package: "BismuthWire")],
                linkerSettings: [.linkedFramework("Vision")]),
        .target(name: "BismuthBrowse", dependencies: ["BismuthCore"], resources: [.copy("Scripts")],
                linkerSettings: [.linkedFramework("WebKit")]),
        .target(name: "BismuthAgents", dependencies: ["BismuthCore"]),
        .target(name: "BismuthKit", dependencies: [
            "BismuthCore", "BismuthBrowse", "BismuthAgents",
            .product(name: "MetalUI", package: "MetalUI"),
            .product(name: "MetalUIMarkdown", package: "MetalUI"),
            .product(name: "Sparkle", package: "Sparkle"),
        ]),
        .executableTarget(name: "BismuthFakeEngine", dependencies: ["BismuthCore"]),
        .executableTarget(name: "harness", dependencies: [
            "BismuthCore", "BismuthKit",
            .product(name: "BismuthWire", package: "BismuthWire"),
            .product(name: "MetalUI", package: "MetalUI"),
        ]),
    ],
    swiftLanguageModes: [.v6]
)
SWIFT
  print -u2 "building $side ($(<$dir/commit), MetalUI $(<$work/metalui-commit))..."
  local started=$SECONDS
  local flags=(-c release --package-path $dir/pkg --scratch-path $dir/build)
  swift build -j 4 $flags >&2
  local products=$(swift build $flags --show-bin-path)
  cp $products/harness $products/BismuthFakeEngine $dir/bin/
  cp -R $products/*.bundle $products/Sparkle.framework $dir/bin/
  rm -rf "${dir:?}/build" "${dir:?}/pkg"
  print -u2 "built $side in $(( SECONDS - started )) s"
}

# Said before the builds, which take minutes.
if [[ -z $build ]]; then
  require_lock
  require_memory
fi

if [[ -n $build ]]; then
  case $build in
    before) build_side before $before ;;
    after) build_side after $after ;;
    *) print -u2 "--build takes before or after"; exit 2 ;;
  esac
  exit 0
fi
if (( ! skip )); then
  [[ $only == after ]] || build_side before $before
  [[ $only == before ]] || build_side after $after
fi

results=$root/Bench/results/messages-look/$(date +%Y%m%d-%H%M%S)${quick:+-quick}
mkdir -p $results
print_table() {
  print -r -- $header
  if [[ -n $only ]]; then
    print "one side only, no table; its numbers are in $results/"
  else
    python3 -I $here/report.py $results | tee $results/table.md
  fi
}

# A run that stops the script leaves the finished runs' table behind, and never a status of 0.
header="" done_all=0 scratch=""
finish() {
  local failed=$?
  if (( ! done_all )); then
    print -u2 "stopped before the last run ended"
    print "PARTIAL: not every run was made."
    print_table || print -u2 "no table: a side has no finished run"
  fi
  print -u2 "the runs' numbers are kept in $results"
  [[ -z $scratch ]] || rm -rf "${scratch:?}"
  cleanup
  (( done_all )) || exit $(( failed ? failed : 1 ))
}
trap finish EXIT

# Each run has a data folder and a home of its own, so nothing of the user's is read or written.
run() {
  local side=$1 out=$2 size=${3:-}
  require_memory
  scratch=$(mktemp -d ${work:?}/run.XXXXXX)
  mkdir -p $scratch/home
  local harness=$work/$side/bin/harness
  CFFIXED_USER_HOME=$scratch/home $harness generate $scratch/data $size
  CFFIXED_USER_HOME=$scratch/home $harness run $scratch/data $work/$side/bin/BismuthFakeEngine $out $size
  rm -rf "${scratch:?}"
  scratch=""
}

if [[ -n $only ]]; then
  order=($only)
elif (( $#quick )); then
  order=(before after)
else
  order=(before after after before before after)
fi
side_words() {
  [[ -r $work/$1/commit ]] && print -r -- "$1 $(<$work/$1/commit) with $(<$work/$1/themes)"
}
sides=()
for side in before after; do
  [[ -z $only || $only == $side ]] && sides+=("$(side_words $side)")
done
header=${(j:, :)sides}
header+=", MetalUI $(<$work/metalui-commit)"
(( $#quick )) && header+=" (quick: small chats, one run each; proves the tool, not the speed)"
print -r -- $header > $results/commits.txt

# A new binary's very first launch is slower (the system checks it), so each side is run once, small, and thrown away.
print -u2 "warming up..."
for side in ${(u)order}; do run $side $work/warmup.json --quick; done
typeset -A count
for side in $order; do
  count[$side]=$(( ${count[$side]:-0} + 1 ))
  print -u2 "run $side ${count[$side]}..."
  started=$SECONDS
  run $side $results/$side-${count[$side]}.json $quick
  print -u2 "run took $(( SECONDS - started )) s"
done

done_all=1
print_table
