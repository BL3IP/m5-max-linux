#!/usr/bin/python3
"""m5-delta-report: put measurements of macOS and Linux on the same Mac side by side.

  m5-delta-report.py LINUX.json MACOS.json [--html FILE]

LINUX.json comes from m5-parity-bench.py --json, MACOS.json from bench/macos-parity.sh. Prints a
Markdown table, and writes a page with bars if asked. The percentages say how much of macOS's speed
Linux reaches: 100% is the same, more is better for every row, also where less is better (power,
waiting times). A value that only one side has is shown, and never counted.
"""
import argparse
import html
import json
import sys

LESS_IS_BETTER = {"W", "us", "ns", "ms", "s", "C"}
CLOSE = 3       # percent that count as equal


def share(linux, macos):
    if not linux or not macos or not linux["value"] or not macos["value"]:
        return None
    if linux["unit"] != macos["unit"]:
        raise SystemExit(f"units differ: {linux['unit']} and {macos['unit']}")
    ratio = linux["value"] / macos["value"]
    return 100 * (1 / ratio if linux["unit"] in LESS_IS_BETTER else ratio)


def word(percent):
    if percent is None:
        return "only one side"
    if abs(percent - 100) <= CLOSE:
        return "equal"
    return "Linux ahead" if percent > 100 else "macOS ahead"


def rows(linux, macos):
    ours = {n: r for n, r in linux["results"].items() if "value" in r}
    theirs = {n: r for n, r in macos["results"].items() if "value" in r}
    for name in [*ours, *(n for n in theirs if n not in ours)]:
        a, b = ours.get(name), theirs.get(name)
        percent = share(a, b)
        show = lambda r: f"{r['value']:,.4g}" if r and r["value"] < 10000 else f"{r['value']:,.0f}" if r else "–"
        yield name, (a or b)["unit"], show(a), show(b), percent, word(percent)


def summary(table):
    counted = [r[4] for r in table if r[4] is not None]
    if not counted:
        return "Nothing to compare yet."
    words = [r[5] for r in table]
    return (f"{len(counted)} measurements on both systems: Linux is ahead in {words.count('Linux ahead')}, equal in "
            f"{words.count('equal')}, behind in {words.count('macOS ahead')}. {words.count('only one side')} exist on one side only.")


def markdown(table, head):
    lines = [head, "", summary(table), "", "| Test | Unit | Linux | macOS | Linux reaches | |", "|---|---|---:|---:|---:|---|"]
    lines += [f"| {n} | {u} | {a} | {b} | {'–' if p is None else f'{p:.0f}%'} | {w} |" for n, u, a, b, p, w in table]
    return "\n".join(lines)


def page(table, head):
    body = []
    for name, unit, a, b, percent, what in table:
        bar = "" if percent is None else (f"<div class=bar><i style='width:{min(percent, 200) / 2:.1f}%' class={'good' if percent >= 100 - CLOSE else 'less'}>"
                                          f"</i><b></b></div><span>{percent:.0f}%</span>")
        body.append(f"<tr><td>{html.escape(name)}<td class=n>{a}<td class=n>{b}<td>{html.escape(unit)}<td class=c>{bar}<td>{what}")
    return ("<!doctype html><meta charset=utf-8><meta name=viewport content='width=device-width'><title>Linux and macOS on the M5 Max</title><style>"
            ":root{color-scheme:light dark}body{font:16px/1.5 system-ui;max-width:64rem;margin:2rem auto;padding:0 1rem}table{border-collapse:collapse;width:100%}"
            "td,th{text-align:left;padding:.4rem .8rem .4rem 0;border-bottom:1px solid #8884}.n{text-align:right;font-variant-numeric:tabular-nums}"
            ".c{display:flex;gap:.6rem;align-items:center}.bar{position:relative;flex:1;min-width:8rem;height:.7rem;background:#8883}"
            ".bar i{position:absolute;inset:0 auto 0 0}.bar b{position:absolute;left:50%;top:-.2rem;bottom:-.2rem;border-left:2px solid currentColor}"
            ".good{background:#1a7f37}.less{background:#bf8700}</style>"
            f"<h1>Linux and macOS on the same Mac</h1><p>{html.escape(head)}<p>{html.escape(summary(table))} The mark in each bar is macOS."
            "<table><tr><th>Test<th class=n>Linux<th class=n>macOS<th>Unit<th>Linux reaches<th>" + "".join(body) + "</table>\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("linux")
    parser.add_argument("macos")
    parser.add_argument("--html", metavar="FILE")
    args = parser.parse_args()
    with open(args.linux, encoding="utf-8") as a, open(args.macos, encoding="utf-8") as b:
        linux, macos = json.load(a), json.load(b)
    table = list(rows(linux, macos))
    head = f"Linux {linux.get('kernel', '?')} with Mesa {linux.get('mesa', '?')} ({linux.get('date', '?')}); {macos.get('system', 'macOS')} ({macos.get('date', '?')})"
    print(markdown(table, head))
    if args.html:
        with open(args.html, "w", encoding="utf-8") as f:
            f.write(page(table, head))
    return 0


if __name__ == "__main__":
    sys.exit(main())
