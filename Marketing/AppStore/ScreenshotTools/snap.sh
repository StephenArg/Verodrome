#!/bin/bash
# snap.sh <udid> <display-uuid> <outfile> [ENV=VALUE ...]  — relaunch the shot app with env and capture once settled.
UDID=$1; DISP=$2; OUT=$3; shift 3
BID=com.verodrome.app.shot
xcrun simctl terminate $UDID $BID >/dev/null 2>&1
args=(); for kv in "$@"; do args+=("SIMCTL_CHILD_$kv"); done
env "${args[@]}" xcrun simctl launch $UDID $BID >/dev/null || exit 1
prev=""; for i in $(seq 1 120); do
  xcrun simctl io $UDID screenshot --display=$DISP --type=png "$OUT.tmp.png" >/dev/null 2>&1
  if [ $i -gt ${MINFRAMES:-8} ] && [ -n "$prev" ] && cmp -s "$OUT.tmp.png" "$prev"; then mv "$OUT.tmp.png" "$OUT"; rm -f "$prev"; echo "settled after $i frames: $OUT"; exit 0; fi
  [ -n "$prev" ] && rm -f "$prev"; mv "$OUT.tmp.png" "$OUT.prev.png"; prev="$OUT.prev.png"
done
mv "$prev" "$OUT"; echo "never settled: $OUT"
