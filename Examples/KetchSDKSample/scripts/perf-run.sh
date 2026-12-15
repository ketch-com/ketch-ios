#!/usr/bin/env bash
# Measures SDK load → banner painted in the sample app on a simulator, N times.
#
#   scripts/perf-run.sh [--runs N] [--cache cold|warm] [--device NAME|UDID] [--label TEXT] [--reinstall] [--no-build]
#
#   --runs N       launches to measure (default 5)
#   --cache cold   (default) every launch starts with no WebKit data: empty HTTP cache, no consent
#   --cache warm   every launch starts with no consent state but a fresh HTTP cache: an unmeasured
#                  priming launch runs right before each measured one, so boot.js, ketch-sdk.js,
#                  config.json and ip come from disk while their Cache-Control max-age keeps them fresh. consent get/update are POSTs
#                  and always hit the network.
#   --device       simulator name or UDID (default: first booted)
#   --label        free text stored with each run (e.g. "baseline", "3g")
#   --reinstall    uninstall + install before every launch, so no app process state survives
#                  (cold only: reinstalling wipes the HTTP cache)
#   --no-build     reuse the last build in ./build
#
# Every launch uses a new identity, so the server has no stored consent and the banner shows.
# Each measured run's console log and JSON timeline land in perf-results/<timestamp>/.
set -euo pipefail

cd "$(dirname "$0")/.."
RUNS=5 CACHE=cold DEVICE="" LABEL="" REINSTALL=0 BUILD=1
while [ $# -gt 0 ]; do
  case "$1" in
    --runs) RUNS="$2"; shift 2 ;;
    --cache) CACHE="$2"; shift 2 ;;
    --device) DEVICE="$2"; shift 2 ;;
    --label) LABEL="$2"; shift 2 ;;
    --reinstall) REINSTALL=1; shift ;;
    --no-build) BUILD=0; shift ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done
case "$CACHE" in cold|warm) ;; *) echo "--cache must be cold or warm" >&2; exit 2 ;; esac
if [ "$CACHE" = warm ] && [ "$REINSTALL" = 1 ]; then
  echo "--reinstall wipes the HTTP cache; it can't be combined with --cache warm" >&2; exit 2
fi

if [ -z "$DEVICE" ]; then
  DEVICE=$(xcrun simctl list devices booted -j | python3 -c 'import json,sys; d=[x for v in json.load(sys.stdin)["devices"].values() for x in v]; print(d[0]["udid"] if d else "")')
  [ -n "$DEVICE" ] || { echo "no booted simulator; pass --device" >&2; exit 1; }
fi
xcrun simctl boot "$DEVICE" 2>/dev/null || true

APP="build/Build/Products/Debug-iphonesimulator/KetchSDK_Example.app"
if [ "$BUILD" = 1 ]; then
  echo "building…"
  xcodebuild -project KetchSDK.xcodeproj -scheme KetchSDK-Example -configuration Debug \
    -destination "platform=iOS Simulator,id=$(xcrun simctl list devices -j | python3 -c "import json,sys; d=[x for v in json.load(sys.stdin)['devices'].values() for x in v if '$DEVICE' in (x['udid'], x['name'])]; print(d[0]['udid'])")" \
    -derivedDataPath build -quiet build
fi
BUNDLE=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$APP/Info.plist")

OUT="perf-results/$(date +%Y%m%d-%H%M%S)-$CACHE${LABEL:+-$LABEL}"
mkdir -p "$OUT"

# One launch: waits for the tracer's summary, then keeps (or drops) its JSON timeline.
# Also records bytes received by the app's WebKit networking process (one per app launch), which
# shows whether cacheable responses really came from disk: warm runs should receive only the
# consent/log calls and TLS.
launch() { # $1 = log path, $2 = keep JSON (1|0), $3 = label
  local log="$1" keep="$2" label="$3" pid data netpid
  xcrun simctl terminate "$DEVICE" "$BUNDLE" 2>/dev/null || true
  # Drop timelines left by launches outside this script.
  rm -rf "$(xcrun simctl get_app_container "$DEVICE" "$BUNDLE" data 2>/dev/null)/Documents/ketch-perf"
  xcrun simctl launch --console-pty "$DEVICE" "$BUNDLE" \
    -KetchPerfCache "$CACHE" -KetchPerfFreshIdentity YES -KetchPerfLabel "$label" > "$log" 2>&1 &
  pid=$!
  for _ in $(seq 1 180); do
    grep -q "===== end run" "$log" 2>/dev/null && break
    sleep 0.5
  done
  sleep 0.5   # let the JSON write land
  netpid=$(pgrep -n -f "RuntimeRoot.*WebKit.Networking" || true)
  [ -n "$netpid" ] && nettop -P -L 1 -x -J bytes_in -p "$netpid" 2>/dev/null | tail -n +2 | cut -d, -f2 > "${log%.log}.bytes" || true
  data=$(xcrun simctl get_app_container "$DEVICE" "$BUNDLE" data)
  [ "$keep" = 1 ] && cp "$data"/Documents/ketch-perf/*.json "$OUT/" 2>/dev/null || true
  rm -rf "$data/Documents/ketch-perf"
  xcrun simctl terminate "$DEVICE" "$BUNDLE" 2>/dev/null || true
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

[ "$REINSTALL" = 1 ] || xcrun simctl install "$DEVICE" "$APP"

for i in $(seq 1 "$RUNS"); do
  if [ "$REINSTALL" = 1 ]; then
    xcrun simctl uninstall "$DEVICE" "$BUNDLE" 2>/dev/null || true
    xcrun simctl install "$DEVICE" "$APP"
  fi
  [ "$CACHE" = warm ] && launch "$OUT/prime-$i.log" 0 "prime"
  launch "$OUT/run-$i.log" 1 "${LABEL:-$CACHE}"
  painted=$(tr -d '\r' < "$OUT/run-$i.log" | grep -m1 -E '\]   banner visible' | awk '{print $NF}')
  echo "run $i: banner visible at ${painted:-—} ms, WebKit received $(cat "$OUT/run-$i.bytes" 2>/dev/null || echo '?') bytes"
done

python3 - "$OUT" <<'EOF'
import json, glob, statistics, sys
out = sys.argv[1]
runs = [json.load(open(p)) for p in sorted(glob.glob(f"{out}/*.json"))]
def received(i):
    try: return int(open(f"{out}/run-{i+1}.bytes").read().strip())
    except Exception: return None
if not runs:
    sys.exit("no JSON timelines found")
names = [m["name"] for m in runs[0]["milestones"]]
print(f"\n{len(runs)} runs — {runs[0]['device']} — {out}")
print(f"{'milestone (ms from t0)':32}" + "".join(f"{'#'+str(i+1):>8}" for i in range(len(runs))) + f"{'median':>9}")
for name in names:
    vals = [next((m["ms"] for m in r["milestones"] if m["name"] == name), None) for r in runs]
    present = [v for v in vals if v is not None]
    med = f"{statistics.median(present):9.0f}" if present else f"{'—':>9}"
    print(f"{name:32}" + "".join(f"{v:8.0f}" if v is not None else f"{'—':>8}" for v in vals) + med)

vals = [received(i) for i in range(len(runs))]
present = [v for v in vals if v is not None]
print(f"{'WebKit KB received':32}" + "".join(f"{v/1024:8.1f}" if v is not None else f"{'—':>8}" for v in vals)
      + (f"{statistics.median(present)/1024:9.1f}" if present else f"{'—':>9}"))

print(f"\n{'network call took (ms)':32}" + "".join(f"{'#'+str(i+1):>8}" for i in range(len(runs))) + f"{'median':>9}")
for name in [n + " network call" for n in ["boot.js", "ketch-sdk.js", "ip", "config.json", "consent get", "consent update"]]:
    vals = []
    for r in runs:
        e = next((e for e in r["entries"] if e["name"] == name and e.get("end")), None)
        vals.append(e["end"] - e["t"] if e else None)
    present = [v for v in vals if v is not None]
    med = f"{statistics.median(present):9.0f}" if present else f"{'—':>9}"
    print(f"{name:32}" + "".join(f"{v:8.0f}" if v is not None else f"{'—':>8}" for v in vals) + med)
EOF
