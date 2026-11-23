#!/usr/bin/env bash
# node-disk-monitor.sh — daily disk-usage snapshots of a node pod's data directory.
#
# Watches /opt/jcloudnode/data (blob/attachment temp dir, logs, scripts, support zips — see
# jcloud.conf) and records once per day, into a CSV history:
#   fs     used / total bytes of the volume holding the data dir        (df)
#   total  size + file count of the whole data dir                      (du, find)
#   dir    size + file count of each top-level subdir, plus one row for the loose files
#          directly in the data dir ("(top-level files)" — where attachment blobs land)
#   stale  size + count of files older than STALE_DAYS (attachments that were never cleaned up)
# It also saves the day's largest files (like `ls -lS`) to largest-<node>-<date>.txt.
#
# Usage:
#   node-disk-monitor.sh collect          take today's snapshot (re-running replaces today's);
#                                         exits 2 if the volume is above FS_ALERT_PCT
#   node-disk-monitor.sh report [DAYS]    daily growth table + growth per subdir (default 14 days)
#
# Config (env vars):
#   POD              pod to inspect via `kubectl exec`; unset = run against the local machine
#                    (i.e. the script itself runs inside the pod)
#   NAMESPACE        kubectl namespace                         (default: current context's)
#   KUBE_CONTEXT     kubectl context                           (default: current)
#   CONTAINER        container in the pod                      (default: pod's default)
#   NODE_NAME        label in the history                      (default: $POD or hostname)
#   DATA_DIR         directory to watch                        (default: /opt/jcloudnode/data)
#   OUT_DIR          where history + largest-file lists go     (default: .)
#   STALE_DAYS       age after which a file counts as stale    (default: 2)
#   LARGEST_N        how many largest files to save per day    (default: 25)
#   FS_ALERT_PCT     volume-usage alert threshold              (default: 85)
#   SLACK_WEBHOOK_URL  if set, alerts are also posted there
#
# Cron on a box with kubectl access (00:05 UTC daily):
#   5 0 * * * POD=jcloudnode-0 NAMESPACE=prod OUT_DIR=/var/lib/disk-monitor /opt/node-disk-monitor.sh collect >> /var/log/node-disk-monitor.log 2>&1

set -euo pipefail

DATA_DIR="${DATA_DIR:-/opt/jcloudnode/data}"
NODE_NAME="${NODE_NAME:-${POD:-$(hostname)}}"
OUT_DIR="${OUT_DIR:-.}"
STALE_DAYS="${STALE_DAYS:-2}"
LARGEST_N="${LARGEST_N:-25}"
FS_ALERT_PCT="${FS_ALERT_PCT:-85}"
HISTORY_FILE="$OUT_DIR/disk-history-${NODE_NAME}.csv"
HEADER="date,node,kind,name,bytes,files"

# Runs on the pod (POSIX sh + df/du/find/ls/sort only). Args: data dir, stale days, largest N.
# Prints CSV-ish rows "kind,name,bytes,files" and largest-file lines prefixed "big|".
REMOTE_SCRIPT='
D="${1%/}"; S="$2"; N="$3"
[ -d "$D" ] || { echo "no such dir: $D" >&2; exit 1; }
sz() { awk -v k="$1" -v n="$2" "{ s += \$1; c++ } END { printf \"%s,%s,%d,%d\\n\", k, n, s * 1024, c }"; }
df -Pk "$D" | awk "NR==2 { printf \"fs,%s,%d,%d\\n\", \$6, \$3 * 1024, (\$3 + \$4) * 1024 }"
t=$(du -sk "$D" | awk "{ print \$1 }"); c=$(find "$D" -type f | wc -l)
echo "total,$D,$((t * 1024)),$c"
for e in "$D"/* "$D"/.[!.]*; do
  [ -d "$e" ] && [ ! -L "$e" ] || continue
  b=$(du -sk "$e" | awk "{ print \$1 }"); c=$(find "$e" -type f | wc -l)
  echo "dir,$(basename "$e" | tr , _),$((b * 1024)),$c"
done
find "$D" -maxdepth 1 -type f -exec du -k {} + | sz dir "(top-level files)"
find "$D" -type f -mtime +"$S" -exec du -k {} + | sz stale "older than ${S}d"
find "$D" -type f -size +1024k -exec ls -l {} + 2>/dev/null | sort -k5,5nr | head -n "$N" | sed "s/^/big|/"
'

snapshot() {
  if [ -n "${POD:-}" ]; then
    local k=(kubectl)
    [ -n "${KUBE_CONTEXT:-}" ] && k+=(--context "$KUBE_CONTEXT")
    [ -n "${NAMESPACE:-}" ] && k+=(-n "$NAMESPACE")
    k+=(exec -i "$POD")
    [ -n "${CONTAINER:-}" ] && k+=(-c "$CONTAINER")
    printf '%s' "$REMOTE_SCRIPT" | "${k[@]}" -- sh -s "$DATA_DIR" "$STALE_DAYS" "$LARGEST_N"
  else
    printf '%s' "$REMOTE_SCRIPT" | sh -s "$DATA_DIR" "$STALE_DAYS" "$LARGEST_N"
  fi
}

alert() {
  echo "ALERT: $1" >&2
  if [ -n "${SLACK_WEBHOOK_URL:-}" ]; then
    curl -fsS -X POST -H 'Content-Type: application/json' \
      --data "{\"text\":\"[disk] ${NODE_NAME}: $1\"}" "$SLACK_WEBHOOK_URL" >/dev/null || true
  fi
}

collect() {
  local d raw rows pct
  d=$(date -u +%F)
  mkdir -p "$OUT_DIR"
  raw=$(snapshot)
  rows=$(printf '%s\n' "$raw" | grep -v '^big|' | sed "s/^/${d},${NODE_NAME},/")
  printf '%s\n' "$raw" | grep '^big|' | cut -c5- > "$OUT_DIR/largest-${NODE_NAME}-${d}.txt" || true
  [ -f "$HISTORY_FILE" ] || echo "$HEADER" > "$HISTORY_FILE"
  # Drop any earlier snapshot for today so re-runs are idempotent, then append.
  awk -F',' -v d="$d" -v n="$NODE_NAME" '!($1==d && $2==n)' "$HISTORY_FILE" > "$HISTORY_FILE.tmp"
  printf '%s\n' "$rows" >> "$HISTORY_FILE.tmp"
  mv "$HISTORY_FILE.tmp" "$HISTORY_FILE"
  echo "$d $NODE_NAME: $(printf '%s\n' "$rows" | wc -l | tr -d ' ') rows -> $HISTORY_FILE"

  pct=$(printf '%s\n' "$rows" | awk -F',' '$3=="fs" && $6>0 { printf "%d", 100*$5/$6 }')
  if [ -n "$pct" ] && [ "$pct" -ge "$FS_ALERT_PCT" ]; then
    alert "volume for $DATA_DIR at ${pct}% (threshold ${FS_ALERT_PCT}%)"; return 2
  fi
}

report() {
  local days="${1:-14}"
  [ -f "$HISTORY_FILE" ] || { echo "no history at $HISTORY_FILE" >&2; exit 1; }
  awk -F',' -v days="$days" -v node="$NODE_NAME" '
    function h(b,  a, u, i) {                       # human-readable bytes, signed
      a = b < 0 ? -b : b; split("B KB MB GB TB", u, " ")
      for (i = 1; a >= 1024 && i < 5; i++) a /= 1024
      return sprintf("%s%.1f %s", b < 0 ? "-" : "", a, u[i])
    }
    function jd(s,  y, m, d) {                      # YYYY-MM-DD -> day number
      y = substr(s, 1, 4) + 0; m = substr(s, 6, 2) + 0; d = substr(s, 9, 2) + 0
      if (m < 3) { y--; m += 12 }
      return int(365.25 * (y + 4716)) + int(30.6001 * (m + 1)) + d
    }
    NR == 1 || $2 != node { next }
    { seen[$1] = 1 }
    $3 == "fs"    { fsu[$1] = $5; fsc[$1] = $6 }
    $3 == "total" { tot[$1] = $5; cnt[$1] = $6 }
    $3 == "stale" { st[$1] = $5; stc[$1] = $6; stl = $4 }
    $3 == "dir"   { db[$1, $4] = $5; dc[$1, $4] = $6; dn[$4] = 1 }
    END {
      n = 0; for (d in seen) dates[++n] = d
      for (i = 2; i <= n; i++) for (j = i; j > 1 && dates[j-1] > dates[j]; j--) { t = dates[j]; dates[j] = dates[j-1]; dates[j-1] = t }
      start = n - days + 1; if (start < 1) start = 1
      printf "Node %s — %d snapshot(s); stale = files %s\n\n", node, n - start + 1, stl
      printf "%-10s  %10s  %5s  %10s  %10s  %9s  %10s  %7s\n", "date", "vol used", "vol%", "data dir", "Δ/day", "files", "stale", "stale #"
      for (i = start; i <= n; i++) {
        d = dates[i]; p = (i > 1) ? dates[i-1] : ""
        dd = (p != "" && (p in tot)) ? h((tot[d] - tot[p]) / (jd(d) - jd(p))) : "-"
        printf "%-10s  %10s  %4.0f%%  %10s  %10s  %9d  %10s  %7s\n", d, h(fsu[d]),
          (fsc[d] > 0) ? 100 * fsu[d] / fsc[d] : 0, h(tot[d]), dd, cnt[d], h(st[d]), stc[d]
      }
      if (n - start < 1) { print "\n(need 2+ snapshots for growth)"; exit }
      first = dates[start]; last = dates[n]; span = jd(last) - jd(first)
      printf "\nGrowth per location %s → %s (%d day(s))\n\n", first, last, span
      printf "%-28s  %10s  %10s  %10s  %9s\n", "location", "size now", "growth", "per day", "files Δ"
      m = 0
      for (t in dn) if ((last SUBSEP t) in db) {
        g = db[last, t] - (((first SUBSEP t) in db) ? db[first, t] : 0)
        names[++m] = t; grow[t] = g
      }
      for (i = 2; i <= m; i++) for (j = i; j > 1 && grow[names[j-1]] < grow[names[j]]; j--) { t = names[j]; names[j] = names[j-1]; names[j-1] = t }
      for (i = 1; i <= m; i++) {
        t = names[i]
        printf "%-28s  %10s  %10s  %10s  %9d\n", t, h(db[last, t]), h(grow[t]), h(grow[t] / span),
          dc[last, t] - dc[first, t]
      }
      if ((fsc[last] - fsu[last]) > 0 && tot[last] > tot[first]) {
        rate = (tot[last] - tot[first]) / span
        printf "\nAt %s/day the volume (%s free) fills in ~%d day(s).\n", h(rate), h(fsc[last] - fsu[last]), (fsc[last] - fsu[last]) / rate
      }
    }' "$HISTORY_FILE"
}

case "${1:-}" in
  collect) collect ;;
  report)  report "${2:-14}" ;;
  *) sed -n '2,32p' "$0"; exit 1 ;;
esac
