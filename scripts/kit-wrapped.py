"""Aggregate gate receipts locally. Raw identifiers and prose never enter output."""
import argparse
from collections import Counter
from datetime import datetime, timedelta
import json
import math
import os
from pathlib import Path
import re
import sys

LANES = {"claude", "codex", "deepseek", "glm", "ergo", "check",
         "deterministic", "unavailable", "custom-cmd", "file-debug"}


def summary(lines, now, year=None, days=None):
    start = now - timedelta(days=days) if days else datetime(year or now.year, 1, 1)
    end = now if days or start.year == now.year else datetime(start.year, 12, 31, 23, 59, 59, 999999)
    mix, results, buckets, coverage, totals, attempts = (Counter() for _ in range(6))
    projects, invalid = set(), 0
    first = last = None
    for line in lines:
        try:
            row = json.loads(line)
            stamp = datetime.fromisoformat(row["ts"].replace("Z", "+00:00"))
            if stamp.tzinfo:
                stamp = stamp.astimezone().replace(tzinfo=None)
            if stamp > now:
                raise ValueError()
        except (AttributeError, TypeError, KeyError, ValueError, OverflowError, RecursionError, OSError):
            invalid += 1
            continue
        if not start <= stamp <= end:
            continue
        first = min(stamp, first or stamp)
        last = max(stamp, last or stamp)
        buckets[stamp.strftime("%Y-%m-%d" if days else "%Y-%m")] += 1
        lane = row.get("reviewer")
        mix[lane if isinstance(lane, str) and lane in LANES else "other"] += 1
        match = re.match(r"^GATE: (APPROVED|REVISE)(?:\s|$)", str(row.get("result")))
        results[match[1] if match else "UNKNOWN"] += 1
        repo, target = row.get("gh_repo"), row.get("target")
        if isinstance(repo, str) and re.fullmatch(r"[\w.-]+/[\w.-]+", repo):
            projects.add(repo.lower())
            if isinstance(target, str) and re.fullmatch(r"pr#[1-9]\d*", target):
                attempts[repo.lower(), target] += 1
        for field in ("in", "out", "cached", "cost_usd", "duration_ms"):
            val = row.get(field)
            if type(val) is int and 0 <= val <= 10**16 or (
                field in ("cost_usd", "duration_ms") and type(val) is float
                and math.isfinite(val) and 0 <= val <= 10**16
            ):
                coverage[field] += 1
                totals[field] += val
    return dict(period=f"Last {days} days" if days else str(start.year),
                from_date=start.date().isoformat(), through=end.date().isoformat(),
                first=first.date().isoformat() if first else None,
                last=last.date().isoformat() if last else None,
                runs=sum(results.values()), approved=results["APPROVED"], revise=results["REVISE"],
                unknown=results["UNKNOWN"], invalid_or_future_lines=invalid,
                projects=len(projects), prs=len(attempts), repeat_runs=sum(attempts.values())-len(attempts),
                reviewers=dict(mix.most_common()), trend=dict(sorted(buckets.items())),
                totals=dict(totals), measured_runs=dict(coverage))


def dashboard(r):
    n = r["runs"]
    def measured(key, factor=1, unit=""):
        count = r["measured_runs"].get(key, 0)
        if not count:
            return "Unavailable"
        value = r["totals"][key] / factor
        digits = 4 if key == "cost_usd" else 1 if factor != 1 else 0
        return f"{value:,.{digits}f}{unit} ({count}/{n})"

    title = "Turbo Rig Wrapped  /  " + r["period"]
    span = r["from_date"] + " to " + r["through"]
    if n:
        span += "   ·   Recorded " + r["first"] + " to " + r["last"]
    else:
        span += "   ·   No runs recorded"
    cards = [("Gate runs", n), ("Approved", r["approved"]), ("Revise", r["revise"]),
             ("No clear verdict", r["unknown"])]
    stats = [("Attributed projects", r["projects"]), ("Tracked PRs", r["prs"]),
             ("Repeat PR runs", r["repeat_runs"]), ("Input tokens", measured("in")),
             ("Output tokens", measured("out")), ("Cache tokens", measured("cached")),
             ("Duration", measured("duration_ms", 1000, " s")),
             ("Estimated API equivalent", measured("cost_usd", 1, " USD")),
             ("Invalid or future lines in file", r["invalid_or_future_lines"])]
    note = "Usage shows measured runs / all runs. Cache counts can overlap input. Costs are estimates."
    return title, span, cards, stats, note


def render(r, html=False):
    title, span, cards, stats, note = dashboard(r)
    groups = [("Reviewers and checks", r["reviewers"]), ("Activity", r["trend"])]
    if not html:
        print(title, span, sep="\n")
        for k, v in cards + stats:
            print(f"  {k:<32} {v}")
        for label, counts in groups:
            print("\n" + label)
            for k, v in counts.items():
                print(f"  {k:<16} {v:>6}  " + "▰" * max(1, round(24*v/max(counts.values()))))
        print(note)
        return
    # Every dynamic value is a count, a normalized date or a fixed label.
    print("""<!doctype html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none';style-src 'unsafe-inline'">
<title>Turbo Rig Wrapped</title><style>
*{box-sizing:border-box}body{margin:0;background:#071b21;color:#f6f4ea;font:16px/1.5 system-ui}
main{max-width:1000px;margin:auto;padding:6vw 5vw}h1{font-size:clamp(2rem,5vw,4rem);line-height:1.1;
letter-spacing:-.045em;margin:0 0 1rem}h2{font-size:1.15rem;color:#9af1cc;margin:0 0 1rem}
p{color:#b1c7cc}section{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:1rem;margin:2rem 0}
article{background:#102d35;padding:1.2rem;border-radius:14px}strong{display:block;font-size:2.6rem}
header{color:#eeca85;letter-spacing:.16em;font:600 .8rem monospace;margin-bottom:2rem}
div{display:flex;justify-content:space-between;gap:.5rem;padding:.45rem 0;flex-wrap:wrap}
b{font-variant-numeric:tabular-nums}meter{display:block;width:100%;accent-color:#70dbb1}
@media(min-width:680px){section:first-of-type{grid-template-columns:repeat(4,1fr)}}
@media(max-width:620px){section+section{grid-template-columns:1fr}article{padding:.85rem}}
</style><main><header>✳ &nbsp; HOLIDAY EDITION</header>""")
    print(f"<h1>{title}</h1><p>{span}</p><section>")
    for k, v in cards:
        print(f"<article>{k}<strong>{v:,}</strong></article>")
    print("</section><section>")
    for label, counts in groups:
        print(f"<article><h2>{label}</h2>")
        for k, v in counts.items():
            print(f'<div>{k}<b>{v:,}</b></div><meter aria-label="{k}" max="{max(counts.values())}" value="{v}"></meter>')
        if not counts:
            print("<p>No recorded activity</p>")
        print("</article>")
    print("</section><article><h2>Coverage and usage</h2>")
    for k, v in stats:
        print(f"<div>{k}<b>{v}</b></div>")
    print(f"</article><p>{note}</p></main></html>")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(prog="turbo-rig wrapped")
    period = parser.add_mutually_exclusive_group()
    period.add_argument("--year", type=int)
    period.add_argument("--days", type=int, choices=[7, 30])
    fmt = parser.add_mutually_exclusive_group()
    fmt.add_argument("--html", "--share", action="store_true", help="Write a standalone dashboard to stdout")
    fmt.add_argument("--json", action="store_true")
    parser.add_argument("--log", type=Path)
    args = parser.parse_args()
    now = datetime.now()
    if args.year is not None and not 1 <= args.year <= now.year:
        parser.error("Choose a current or past year.")
    log = args.log or Path(os.getenv("RIG_STATE_DIR") or Path.home()/".local/state/turbo-rig")/"gate-log.jsonl"
    try:
        with log.open("rb") as source:
            report = summary(source, now, args.year, args.days)
    except OSError:
        sys.exit("No readable gate history. Run a review or use --log FILE.")
    if args.json:
        print(json.dumps(report, indent=2))
    else:
        render(report, args.html)
