#!/bin/sh
# Mutation test: break the implementation on purpose and confirm the suite
# NOTICES. An assertion that passes both before and after a deliberate break is
# not testing anything, and this repo has found a real gap that way in every
# stage of the surface-painting work.
#
#   sh src/tests/mutate.sh <file> <sed-expr> <label>
#
# e.g.
#   sh src/tests/mutate.sh shared/TDFrame/Core/SectorGeometry.luau \
#       's|local z0 = math.max(quadZ0, cellZ0)|local z0 = cellZ0|' \
#       "wall clip ignores the quad bottom"
#
# Prints one of:
#   caught (N)      the suites reported N failures — the assertions work
#   caught (crash)  the mutation made a suite error out, which also counts
#   SURVIVED        NOTHING failed. Either the mutation is a no-op, or there is
#                   a genuine hole in the tests. Investigate; do not shrug.
#   NOT-APPLIED     the sed matched nothing, so nothing was tested at all
#
# That last case is why this script exists rather than a bare sed: a sed with
# the wrong indentation silently changes nothing, the suite passes, and the
# result looks EXACTLY like a mutation that was correctly caught by design.
# Every mutation must be confirmed to have actually landed.
#
# The original file is always restored, including on interrupt.
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
F="$1"
EXPR="$2"
LABEL="${3:-$EXPR}"

if [ -z "$F" ] || [ -z "$EXPR" ]; then
	echo "usage: sh tests/mutate.sh <file> <sed-expr> [label]" >&2
	exit 2
fi
cd "$ROOT"
if [ ! -f "$F" ]; then
	echo "mutate: no such file: $F" >&2
	exit 2
fi

BAK="$(mktemp /tmp/mutate-backup.XXXXXX)"
cp "$F" "$BAK"
trap 'cp "$BAK" "$F"; rm -f "$BAK"' EXIT INT TERM

# BSD sed (macOS) needs the empty-suffix argument to edit in place.
sed -i '' "$EXPR" "$F"
if cmp -s "$F" "$BAK"; then
	echo "NOT-APPLIED  $LABEL"
	exit 3
fi

SMOKE="$(sh tests/sector-smoke.sh 2>&1)" && SE=0 || SE=$?
TRIP="$(sh tests/sector-serialize-roundtrip.sh 2>&1)" && RE=0 || RE=$?
N=$(printf '%s\n' "$SMOKE" | grep -c '^FAIL' || true)
R=$(printf '%s\n' "$TRIP" | grep -c '^FAIL' || true)
T=$((N + R))

# A mutation that makes a suite CRASH is caught too — without this check a
# syntax error reads as "0 FAIL" and scores as a survivor.
if [ "$T" -gt 0 ]; then
	echo "caught ($T)  $LABEL"
elif [ "$SE" -ne 0 ] || [ "$RE" -ne 0 ]; then
	echo "caught (crash)  $LABEL"
else
	echo "SURVIVED  $LABEL"
fi
