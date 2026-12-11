#!/bin/bash
# Renders every case in render-cases.txt (3D) or CASES (e.g. render-cases2.txt, the other
# file types) with BLINK (default: blink) into OUTDIR.
#   tools/linux/render-cases.sh SAMPLES_DIR OUTDIR [name-filter]
# Used to compare the Linux renderer with the Mac one (see compare.sh).
set -u
here=$(cd "$(dirname "$0")" && pwd)
samples=$1; out=$2; filter=${3:-}
BLINK=${BLINK:-blink}
CASES=${CASES:-render-cases.txt}
# Options every case gets: the 3D defaults (the Mac's own defaults are John's saved
# preferences, so they are spelled out), none for the other file types.
if [ "$CASES" = render-cases.txt ]; then BASE="-w 800 -h 600 --material grey --backdrop dark --lighting studio --floor matte"; else BASE=""; fi
mkdir -p "$out"
grep -v '^#' "$here/$CASES" | while IFS='|' read -r name file opts; do
  name=$(echo $name); file=$(echo $file)
  [ -z "$name" ] && continue
  [ -n "$filter" ] && ! [[ $name =~ $filter ]] && continue
  start=$(date +%s.%N 2>/dev/null || date +%s)
  # shellcheck disable=SC2086
  $BLINK render "$samples/$file" -o "$out/$name.png" $BASE $opts >/dev/null 2>"$out/$name.err" || echo "FAILED $name: $(tail -1 "$out/$name.err")"
  end=$(date +%s.%N 2>/dev/null || date +%s)
  printf "%-12s %6.1fs\n" "$name" "$(awk "BEGIN{print $end - $start}")"
done
