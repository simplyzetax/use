#!/usr/bin/env bash
# No paid calls. The interactive test and private local trace replay are opt-in.
set -euo pipefail
cd "$(dirname "$0")/.."
desktop=false
traces=false
configuration=release
for option in "$@"; do
    case "$option" in
        --desktop) desktop=true ;;
        --traces) traces=true ;;
        --debug) configuration=debug ;;
        *) echo "Usage: scripts/evaluate.sh [--desktop] [--traces] [--debug]" >&2; exit 2 ;;
    esac
done
mkdir -p build/evals
report="$(mktemp -d build/evals/run.XXXXXXXX)"
echo "Reports: $report"
swift test -c "$configuration" 2>&1 | tee "$report/tests.log"
swift build -c "$configuration" --product use-cli
cli="$(swift build -c "$configuration" --show-bin-path)/use-cli"
failed=0
check() {
    local file="$1"
    shift
    "$cli" "$@" | tee "$report/$file" || failed=1
}
check workflows.tsv workflows Evals/workflows.json
check transfer.tsv workflows Evals/transfer.json
check holdout.tsv workflows Evals/holdout.json
check realtime.txt realtime-check --self-test
check ocr.txt ocr-check
if "$traces"; then check replay.json replay; fi
if "$desktop"; then
    check desktop.txt ax-check Evals/desktop.json
    check page.txt ax-page-check
fi
echo "Reports: $report"
exit "$failed"
