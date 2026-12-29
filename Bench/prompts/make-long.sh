#!/bin/sh
# Writes a long prompt of real, non-repeating text: the start of one of Bismuth's own source files, then a question.
# The default size is about 4,000 tokens; `bismuth-bench` prints the real count, so change the size if it is far off.
#   Bench/prompts/make-long.sh <output file> [bytes of source]
set -eu
[ $# -ge 1 ] || { echo "usage: $0 <output file> [bytes of source]" >&2; exit 2; }
root=$(cd "$(dirname "$0")/../.." && pwd)
{
    echo "Here is part of a Swift source file."
    echo
    # Whole lines only, so the file stays valid UTF-8.
    LC_ALL=C awk -v limit="${2:-15000}" '{ used += length($0) + 1 } used > limit { exit } { print }' \
        "$root/Sources/BismuthCore/Models/ModelCatalog.swift"
    echo
    echo "Explain how this code decides which files to list as models, and point out anything that could go wrong."
} > "$1"
