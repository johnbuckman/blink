#!/bin/bash
# Scores pictures against the Mac's: for each NAME.png in MACDIR and OTHERDIR, the RMSE
# (0 = identical, 1 = opposite) of the pair, and a side-by-side sheet (Mac left) in OUT.
#   tools/linux/compare.sh MACDIR OTHERDIR OUT [name-filter]
# Needs ImageMagick 7 (magick).
mac=$1; other=$2; out=$3; filter=${4:-}
mkdir -p "$out"
pairs=()
for f in "$mac"/*.png; do
  n=$(basename "$f" .png)
  [ -n "$filter" ] && ! [[ $n =~ $filter ]] && continue
  if [ ! -f "$other/$n.png" ]; then printf '%-12s missing\n' "$n"; continue; fi
  # Compare over the same background so transparent pictures score fairly.
  s=$(magick \( "$f" -background '#808080' -flatten \) \( "$other/$n.png" -background '#808080' -flatten -resize "$(magick identify -format %wx%h! "$f")" \) \
      -metric RMSE -compare -format '%[distortion]' info: 2>/dev/null)
  printf '%-12s %.3f\n' "$n" "$s"
  pairs+=("$f" "$other/$n.png")
done | tee "$out/scores.txt"
ls "$mac"/*.png | while read f; do n=$(basename "$f" .png); [ -n "$filter" ] && ! [[ $n =~ $filter ]] && continue; [ -f "$other/$n.png" ] && echo "$f" && echo "$other/$n.png"; done > "$out/list.txt"
split -l 16 "$out/list.txt" "$out/part-"
i=0
for part in "$out"/part-*; do
  magick montage @"$part" -tile 4x -geometry 360x270+3+3 -background '#808080' "$out/sheet-$i.png"; i=$((i+1)); rm "$part"
done
