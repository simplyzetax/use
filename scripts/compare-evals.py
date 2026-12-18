#!/usr/bin/env python3
"""Compare matched, complete live workflow runs. No network or command output."""
import argparse
import collections
import json
import pathlib
from decimal import Decimal


def summarize(paths, expected):
    runs = []
    cost = Decimal(0)
    missing_cost = 0
    models = set()
    for path in paths:
        lines = path.read_text().splitlines()
        if len(lines) < 3 or not lines[0].startswith("mode=") or lines[0] == "mode=scripted":
            raise ValueError(f"{path} is not a live workflow report")
        models.add(lines[0][5:])
        rows = {}
        for line in lines[2:]:
            fields = line.split("\t")
            if len(fields) < 6:
                raise ValueError(f"{path} contains an incomplete row")
            name, layout, verdict, steps, turns, usd = fields[:6]
            if name in rows or layout != "0" or name not in expected:
                raise ValueError(f"{path} has an unexpected task, layout or duplicate")
            done, total = map(int, steps.split("/"))
            if total != expected[name] or not 0 <= done <= total or (verdict == "pass" and done != total):
                raise ValueError(f"{path} has a different step count for {name}")
            if usd == "-":
                missing_cost += 1
            else:
                cost += Decimal(usd)
            rows[name] = (verdict, int(turns))
        if set(rows) != set(expected):
            raise ValueError(f"{path} does not cover the full dataset")
        runs.append(rows)
    if len(models) != 1 or len(set(p.resolve() for p in paths)) != len(paths):
        raise ValueError("Use distinct runs of a single model in each group")
    outcomes = {name: collections.Counter(run[name][0] for run in runs) for name in expected}
    return dict(model=models.pop(), repeats=len(runs), attempts=len(runs) * len(expected),
                passed=sum(count["pass"] for count in outcomes.values()),
                turns=sum(turns for run in runs for _, turns in run.values()),
                reportedUSD=str(cost.quantize(Decimal("0.000000001"))), missingCosts=missing_cost, tasks=outcomes)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dataset", type=pathlib.Path)
    parser.add_argument("--before", nargs="+", required=True, type=pathlib.Path)
    parser.add_argument("--after", nargs="+", required=True, type=pathlib.Path)
    args = parser.parse_args()
    tasks = json.loads(args.dataset.read_text())
    expected = {task["id"]: len(task["steps"]) for task in tasks}
    if not tasks or len(expected) != len(tasks):
        parser.error("Dataset must be nonempty with unique task IDs")
    try:
        results = {name: summarize(group, expected) for name, group in
                   [("before", args.before), ("after", args.after)]}
    except ValueError as error:
        parser.error(str(error))
    print(json.dumps(results, indent=2, ensure_ascii=False))


if __name__ == "__main__":
    main()
