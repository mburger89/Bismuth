# Prints one table from the runs' JSON files: the median over each side's runs, and the difference.
import json
import statistics
import sys
from pathlib import Path

folder = Path(sys.argv[1])
sides = {}
for side in ("before", "after"):
    runs = [json.loads(path.read_text()) for path in sorted(folder.glob(f"{side}-*.json"))]
    if not runs:
        sys.exit(f"no {side} runs")
    values = {}
    for run in runs:
        for item in run:
            values.setdefault((item["name"], item["unit"]), []).append(item["value"])
    sides[side] = values
    print(f"{side}: {len(runs)} run(s)")


def number(value, signed=False):
    form = ("+" if signed else "") + (".2f" if abs(value) < 100 else ".0f")
    return format(value, form)


def value(name, values):
    """The number a side is judged by: the worst over its runs for a worst frame, else the median."""
    return max(values) if name.endswith("frame worst") else statistics.median(values)


def cell(name, values):
    if not values:
        return "-"
    shown = number(value(name, values))
    if len(values) > 1:
        shown += f" ({number(min(values))} to {number(max(values))})"
    return shown


def beyond(before, after):
    """Whether the two sides' runs lie apart: their ranges do not overlap."""
    if len(before) < 2 or len(after) < 2:
        return "-"
    return "yes" if max(before) < min(after) or max(after) < min(before) else "no"


print()
print("| measure | before | after | difference | beyond the spread |")
print("|---|---:|---:|---:|:---:|")
for key, before in sides["before"].items():
    name, unit = key
    after = sides["after"].get(key, [])
    difference, apart = "-", "-"
    if after:
        b, a = value(name, before), value(name, after)
        difference = number(a - b, signed=True)
        if b:
            difference += f" ({(a - b) / b * 100:+.0f} %)"
        apart = beyond(before, after)
    label = f"{name} of all runs" if name.endswith("frame worst") else name
    if unit:
        label += f", {unit}"
    print(f"| {label} | {cell(name, before)} | {cell(name, after)} | {difference} | {apart} |")
print()
print('With three runs a side, about one row in ten can say "yes" by chance, so a single "yes" needs a second comparison.')
