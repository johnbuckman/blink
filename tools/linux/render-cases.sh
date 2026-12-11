#!/bin/bash
# Renders every case in render-cases.txt with BLINK (default: blink) into OUTDIR.
#   tools/linux/render-cases.sh SAMPLES_DIR OUTDIR [name-filter]
# Used to compare the Linux renderer with the Mac one (see compare.sh).
set -u
here=$(cd "$(dirname "$0")" && pwd)
samples=$1; out=$2; filter=${3:-}
BLINK=${BLINK:-blink}
mkdir -p "$out"
grep -v '^#' "$here/render-cases.txt" | while IFS='|' read -r name file opts; do
  name=$(echo $name); file=$(echo $file)
  [ -z "$name" ] && continue
  [ -n "$filter" ] && ! [[ $name =~ $filter ]] && continue
  start=$(date +%s.%N 2>/dev/null || date +%s)
  # shellcheck disable=SC2086
  $BLINK render "$samples/$file" -o "$out/$name.png" -w 800 -h 600 --material grey --backdrop dark \
      --lighting studio --floor matte $opts >/dev/null 2>"$out/$name.err" || echo "FAILED $name: $(tail -1 "$out/$name.err")"
  end=$(date +%s.%N 2>/dev/null || date +%s)
  printf "%-12s %6.1fs\n" "$name" "$(awk "BEGIN{print $end - $start}")"
done
