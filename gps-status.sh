#!/usr/bin/env bash
#
# gps-status.sh -- one-shot health report for the GPS + PPS time source
#
# Reports: services, custom cp210x driver, GPS fix, satellites and signal
# quality, PPS pulses, chrony/PPS time accuracy (live + from chrony logs),
# which antenna the module is using, and power / supply health.
#
# Usage:  ./gps-status.sh [-t SECONDS] [--no-antenna] [--show-position] [--color|--no-color]
#   -t, --seconds N    sampling window for fix/satellites/PPS (default 15)
#   --no-antenna       skip the antenna query (see note below)
#   --show-position    also print latitude/longitude (hidden by default)
#   --color, --no-color  force colour on/off (default: on when writing to a
#                      terminal, off when piped; NO_COLOR is honoured; use
#                      --color with 'less -R' to page coloured output)
#   GPS_DEV=/dev/ttyUSBx  override the serial device (default /dev/ttyUSB0)
#
# Needs no sudo. Takes about SECONDS + 22 s (antenna query adds ~10 s).
#
# Antenna query: the module (Adafruit #4279, PA1616 family) only reports
# "$PCD,11,n" after "$CDCMD,33,1*7C". The script switches that on for a few
# seconds and switches it off again ("$CDCMD,33,0*7D"), also on Ctrl-C.
# Nothing is written to flash; it does not touch the clock or PPS.
#
# Every result line starts with a tag and is coloured as a whole line:
#   [OK]   green   good / best quality
#   [FAIR] yellow  intermediate quality (fine, not counted as a problem)
#   [WARN] yellow  needs attention
#   [FAIL] red     error
#   [INFO] cyan tag, neutral
# Per-satellite table: [S+] green strong (>=35 dB-Hz), [S~] yellow fair (25-35),
# [S-] red weak (<25), [S0] grey not received. Satellites below 20 deg elevation
# are judged 5 dB more leniently (their signal is naturally weaker).
# WARN/FAIL lines are repeated in the summary. Exit status: 0 fine (FAIR is
# fine), 1 warnings, 2 failures.

set -uo pipefail

SECS=15; ANT=1; POS=0; COLOR=auto; DEV="${GPS_DEV:-/dev/ttyUSB0}"
usage() { sed -n '3,/^$/{/^$/!p}' "$0" | sed 's/^# \{0,1\}//'; }
while [ $# -gt 0 ]; do
    case "$1" in
        -t|--seconds)    SECS="${2:?missing seconds}"; shift 2 ;;
        --no-antenna)    ANT=0; shift ;;
        --show-position) POS=1; shift ;;
        --color)         COLOR=1; shift ;;
        --no-color)      COLOR=0; shift ;;
        -h|--help)       usage; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done
case "$SECS" in ''|*[!0-9]*) echo "seconds must be a whole number" >&2; exit 2 ;; esac
if [ "$COLOR" = auto ]; then
    if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then COLOR=1; else COLOR=0; fi
fi

TMP="$(mktemp -d)"; OUT="$TMP/report.txt"; ANT_ON=0
cleanup() {
    if [ "$ANT_ON" = 1 ]; then gpsctl --ship '$CDCMD,33,0*7D\r\n' "$DEV" >/dev/null 2>&1; fi
    rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

paint() {
    if [ "$COLOR" = 1 ]; then
        awk 'BEGIN { G="\033[32m"; Y="\033[33m"; R="\033[31m"; C="\033[36m"; D="\033[90m"; B="\033[1m"; Z="\033[0m"; last="" }
        {
            c = ""
            if ($0 ~ /^\[(OK|S\+)\]/) c = G
            else if ($0 ~ /^\[(FAIR|WARN|S~)\]/) c = Y
            else if ($0 ~ /^\[(FAIL|S-)\]/) c = R
            else if ($0 ~ /^\[S0\]/) c = D
            else if ($0 ~ /^== /) c = B
            else if ($0 ~ /^[ \t]/ && last != "") c = last
            if ($0 ~ /^\[INFO\]/) { print C "[INFO]" Z substr($0, 7); last = "" }
            else if (c != "") { print c $0 Z; if ($0 !~ /^[ \t]/) last = c }
            else { print; last = "" }
        }'
    else cat; fi
}
sec() { printf '\n== %s ==\n' "$1"; }
row() { printf '[%s] %s\n' "$1" "$2"; }

report() {
    # ---------------------------------------------------------------- system
    sec "System"
    row INFO "now: $(date '+%F %T %Z')  ($(date -u '+%T') UTC)"
    row INFO "uptime: $(uptime -p)  (booted $(uptime -s))"
    row INFO "kernel: $(uname -r)"
    row INFO "legend: green = good, yellow = intermediate / needs attention, red = error, grey = no signal"

    # -------------------------------------------------------------- services
    sec "Services"
    GPSD_UP=0
    for u in gpsd.service gpsd.socket chrony.service; do
        a="$(systemctl is-active "$u" 2>&1)"; e="$(systemctl is-enabled "$u" 2>&1)"
        if [ "$u" = gpsd.service ]; then
            [ "$a" = active ] && GPSD_UP=1
            if [ "$e" != enabled ]; then
                row WARN "$u: $a, boot-enable=$e  (gpsd only starts when something connects; run: sudo systemctl enable gpsd.service)"
            elif [ "$a" != active ]; then row WARN "$u: $a (enabled)"
            else row OK "$u: active, enabled at boot"; fi
        else
            if [ "$a" = active ]; then row OK "$u: active ($e)"; else row FAIL "$u: $a ($e)"; fi
        fi
    done
    row INFO "gpsd devices: $(grep -E '^DEVICES=' /etc/default/gpsd 2>/dev/null | cut -d= -f2- | tr -d '"')"

    # ---------------------------------------------------------------- driver
    sec "cp210x driver (PPS needs the custom one)"
    loaded="$(cat /sys/module/cp210x/srcversion 2>/dev/null || true)"
    custom="$(modinfo -F srcversion "/lib/modules/$(uname -r)/updates/cp210x.ko" 2>/dev/null || true)"
    if [ -z "$loaded" ]; then row FAIL "cp210x is not loaded"
    elif [ -n "$custom" ] && [ "$loaded" = "$custom" ]; then row OK "custom PPS driver is loaded (srcversion $loaded)"
    else row FAIL "stock in-tree driver is loaded -> no PPS (loaded $loaded, custom ${custom:-not built for this kernel}); run update_ko.sh"; fi
    initrd="/boot/initrd.img-$(uname -r)"
    if [ -r "$initrd" ] && command -v lsinitramfs >/dev/null 2>&1; then
        # capture first: "lsinitramfs | grep -q" breaks under pipefail
        files="$(lsinitramfs "$initrd" 2>/dev/null)"
        if grep -q 'updates/cp210x' <<<"$files"; then row OK "boot image carries the custom driver (survives reboot)"
        else row WARN "boot image does NOT carry the custom driver; after a reboot the stock one may load (sudo update-initramfs -u -k $(uname -r))"; fi
    fi
    errs="$(journalctl -k -b --no-pager 2>/dev/null | grep -Ei 'cp210x.*(fail|error|malformed|timeout)' | tail -3)"
    if [ -n "$errs" ]; then row WARN "cp210x kernel messages this boot (-110 = port-close timeout; seen when the port is closed/reopened, e.g. stopping gpsd or reloading the module):"; sed 's/^/        /' <<<"$errs"
    else row OK "no cp210x errors in the kernel log this boot"; fi

    # ----------------------------------------------------- fix / sats / PPS
    PPSDIR=""
    for p in /sys/class/pps/pps*; do
        [ -r "$p/path" ] && [ "$(cat "$p/path")" = "$DEV" ] && PPSDIR="$p"
    done
    seq() { sed 's/.*#//' "$1" 2>/dev/null || echo 0; }
    if [ "$GPSD_UP" != 1 ]; then
        sec "GPS fix and satellites"
        row WARN "gpsd is not running; skipped (connecting would start it and change what is being measured)"
        DA=0; DC=0
    else
        A0=0; C0=0
        if [ -n "$PPSDIR" ]; then A0="$(seq "$PPSDIR/assert")"; C0="$(seq "$PPSDIR/clear")"; fi
        timeout $((SECS + 8)) gpspipe -w -x "$SECS" >"$TMP/w.json" 2>/dev/null
        A1=0; C1=0
        if [ -n "$PPSDIR" ]; then A1="$(seq "$PPSDIR/assert")"; C1="$(seq "$PPSDIR/clear")"; fi
        DA=$((A1 - A0)); DC=$((C1 - C0))

        python3 -I - "$TMP/w.json" "$SECS" "$POS" <<'PY'
import json, sys, statistics as st, math
sys.stdout.reconfigure(encoding="utf-8")
path, secs, showpos = sys.argv[1], float(sys.argv[2]), sys.argv[3] == "1"
def row(l, t): print(f"[{l}] {t}")
def sec(t): print(f"\n== {t} ==")
def band(ss, el):
    adj = 5 if 0 < el < 20 else 0
    if ss <= 0: return "S0"
    if ss >= 35 - adj: return "S+"
    if ss >= 25 - adj: return "S~"
    return "S-"
def bar(ss, w=20):
    n = int(round(min(max(ss, 0), 50) / 50 * w))
    return "█" * n + "░" * (w - n)
sky, tpv, dev, dop = [], [], None, {}
for l in open(path, errors="replace"):
    try: o = json.loads(l)
    except Exception: continue
    c = o.get("class")
    if c == "SKY":
        if "satellites" in o: sky.append(o)
        for k in ("hdop", "pdop", "vdop", "tdop", "gdop"):
            if k in o: dop[k] = o[k]
    elif c == "TPV": tpv.append(o)
    elif c == "DEVICES": dev = (o.get("devices") or [None])[0]
    elif c == "DEVICE" and not dev: dev = o

sec("GPS receiver")
if dev: row("INFO", f"{dev.get('path')}: {dev.get('driver')} {dev.get('subtype','')}  {dev.get('bps','?')} baud")
else: row("WARN", "gpsd reported no device")

sec("GPS fix")
if not tpv:
    row("FAIL", "gpsd delivered no position/time reports")
else:
    t = tpv[-1]; mode = t.get("mode", 0)
    names = {0: "unknown", 1: "NO FIX", 2: "2D", 3: "3D"}
    modes = sorted({x.get("mode", 0) for x in tpv})
    lvl = "OK" if mode == 3 else ("WARN" if mode == 2 else "FAIL")
    extra = "" if len(modes) == 1 else f"  (changed during window: {modes})"
    row(lvl, f"fix: {names.get(mode, mode)}   GPS time {t.get('time')}{extra}")
    if mode >= 2:
        if "eph" in t: row("INFO", f"gpsd's own error estimate: horizontal ~{t['eph']:.0f} m, vertical ~{t.get('epv', float('nan')):.0f} m  (conservative: DOP x fixed range error, ignores antenna)")
        pts = [(x["lat"], x["lon"]) for x in tpv if "lat" in x and "lon" in x]
        if len(pts) > 3:
            la = [p[0] for p in pts]; lo = [p[1] for p in pts]
            ns = (max(la) - min(la)) * 111320; ew = (max(lo) - min(lo)) * 111320 * math.cos(math.radians(la[-1]))
            row("INFO", f"actual scatter over {secs:.0f} s: {ns:.1f} m N-S, {ew:.1f} m E-W")
        if showpos and "lat" in t: row("INFO", f"position: {t['lat']:.6f}, {t['lon']:.6f}  altitude {t.get('altMSL', t.get('alt', 0)):.0f} m")

sec("Satellites and signal quality")
if not sky:
    row("FAIL", "no satellite data (SKY) received")
else:
    sats = sky[-1]["satellites"]
    used = [s for s in sats if s.get("used")]
    rec = [s for s in sats if s.get("ss", 0) > 0]
    uu = [sum(1 for s in o["satellites"] if s.get("used")) for o in sky]
    lvl = "OK" if len(used) >= 8 else ("FAIR" if len(used) >= 5 else ("WARN" if len(used) >= 4 else "FAIL"))
    row(lvl, f"{len(sats)} seen, {len(rec)} received (signal > 0), {len(used)} used in the fix   (used over window: min {min(uu)}, max {max(uu)})")
    gn = {0: "GPS", 1: "SBAS", 2: "Galileo", 3: "BeiDou", 5: "QZSS", 6: "GLONASS"}
    by = {}
    for s in sats: by.setdefault(gn.get(s.get("gnssid"), str(s.get("gnssid"))), []).append(s)
    for g, v in sorted(by.items()):
        u = [s for s in v if s.get("used")]; r = [s for s in v if s.get("ss", 0) > 0]
        txt = f"  {g:8s} seen {len(v):2d}  received {len(r):2d}  used {len(u):2d}"
        if u: txt += f"   signal(used) avg {st.mean(s['ss'] for s in u):.1f} max {max(s['ss'] for s in u):.0f} dB-Hz"
        row("INFO", txt)
    row("INFO", f"  {'satellite':<12s}{'elev':>6s}{'azim':>6s}{'dB-Hz':>7s}  {'signal (0-50 dB-Hz)':<22s}status")
    for s_ in sorted(sats, key=lambda x: (-x.get("ss", 0), x.get("PRN", 0))):
        ss = s_.get("ss", 0); el = s_.get("el", 0); az = s_.get("az", 0)
        name = gn.get(s_.get("gnssid"), "?") + " " + str(s_.get("PRN", "?"))
        status = "used in fix" if s_.get("used") else ("received, not used" if ss > 0 else "not received")
        row(band(ss, el), f"  {name:<12s}{el:>5.0f}°{az:>5.0f}°{ss:>7.0f}  {bar(ss)}  {status}")
    row("INFO", "  table: green >=35 dB-Hz strong, yellow 25-35 fair, red <25 weak, grey not received (below 20 deg elevation judged 5 dB more leniently)")
    if dop:
        h = dop.get("hdop"); lv = "OK" if h is not None and h <= 2 else ("FAIR" if h is not None and h <= 5 else "WARN")
        row(lv, "DOP (lower is better; HDOP <2 good): " + "  ".join(f"{k.upper()} {v:.2f}" for k, v in dop.items()))
    if used:
        au = st.mean(s["ss"] for s in used)
        lv = "OK" if au >= 35 else ("FAIR" if au >= 28 else "WARN")
        cnt = {"S+": 0, "S~": 0, "S-": 0}
        for s_ in used: cnt[band(s_.get("ss", 0), s_.get("el", 0)).replace("S0", "S-")] += 1
        row(lv, f"signal strength of used satellites: avg {au:.1f} dB-Hz  ({cnt['S+']} strong, {cnt['S~']} fair, {cnt['S-']} weak; average >=35 good, 28-35 fair, <28 weak)")
    hi = [s for s in sats if s.get("el", 0) >= 45 and s.get("ss", 0) > 0]
    lo = [s for s in sats if 0 < s.get("el", 0) < 20 and s.get("ss", 0) > 0]
    if hi:
        ah = st.mean(s["ss"] for s in hi)
        lv = "OK" if ah >= 40 else ("FAIR" if ah >= 30 else "WARN")
        row(lv, f"high satellites (>=45 deg, n={len(hi)}): avg {ah:.1f} dB-Hz  -> best indicator of antenna/placement (clear-sky active antenna: ~40+)")
    if lo: row("INFO", f"low satellites (<20 deg, n={len(lo)}): avg {st.mean(s['ss'] for s in lo):.1f} dB-Hz")
    blocked = [s for s in sats if s.get("el", 0) >= 30 and s.get("ss", 0) == 0]
    if blocked: row("INFO", "predicted above 30 deg but not received (possible obstruction): " + ", ".join(f"PRN{s['PRN']}@az{s.get('az', 0):.0f}" for s in blocked))
PY
    fi

    sec "PPS pulses"
    if [ -z "$PPSDIR" ]; then
        row FAIL "no kernel PPS device is attached to $DEV (gpsd not running, or stock driver)"
    else
        row INFO "$(basename "$PPSDIR") (name $(cat "$PPSDIR/name")) on $DEV"
        rate="$(awk -v a="$DA" -v c="$DC" -v s="$SECS" 'BEGIN{printf "%.2f", (a+c)/s}')"
        if awk -v r="$rate" 'BEGIN{exit !(r>=0.9 && r<=1.1)}'; then
            row OK "pulses counted by the kernel: $rate per second (assert +$DA, clear +$DC in ${SECS}s; this board records the clear edge)"
        else row FAIL "pulse rate $rate per second (assert +$DA, clear +$DC in ${SECS}s) - expected 1.00"; fi
        row INFO "lifetime counters  assert $(cat "$PPSDIR/assert")   clear $(cat "$PPSDIR/clear")"
    fi

    # ---------------------------------------------------- chrony / time
    sec "Time discipline (chrony)"
    python3 -I - <<'PY'
import subprocess, statistics as st, glob, datetime as dt
def row(l, t): print(f"[{l}] {t}")
def sh(*a):
    try: return subprocess.run(a, capture_output=True, text=True, timeout=10).stdout
    except Exception: return ""
src = [l.split(",") for l in sh("chronyc", "-c", "sources").splitlines() if l.count(",") >= 9]
pps = next((s for s in src if s[2] == "uPPS"), None)
if not pps: row("FAIL", "chrony has no uPPS source")
else:
    sel = pps[1] == "*"; reach = int(pps[5], 8)
    lv = "OK" if sel and reach == 255 else ("WARN" if sel or reach else "FAIL")
    state = {"*": "selected (clock follows PPS)", "+": "combined", "-": "not combined", "?": "unusable", "x": "falseticker", "~": "too variable"}.get(pps[1], pps[1])
    row(lv, f"uPPS: {state}, reach {reach:o} (377 = last 8 polls ok), last sample {float(pps[7])*1e6:+.2f} us, est. error +/-{float(pps[9])*1e6:.2f} us")
nmea = next((s for s in src if s[2] == "GPS"), None)
if nmea: row("INFO", f"NMEA 'GPS' source (labels the second, not used for timing): offset {float(nmea[7])*1e3:+.0f} ms")
tr = sh("chronyc", "-c", "tracking").strip().split(",")
if len(tr) >= 14:
    ref = tr[1]
    lv = "OK" if ref == "uPPS" else "WARN"
    row(lv, f"system clock reference: {ref} (stratum {tr[2]})" + ("" if ref == "uPPS" else "  <- not following PPS"))
    row("INFO", f"system clock is {abs(float(tr[4]))*1e9:.0f} ns {'ahead of' if float(tr[4]) > 0 else 'behind'} the reference; last update {float(tr[5])*1e6:+.2f} us; root dispersion {float(tr[11])*1e6:.1f} us; frequency {float(tr[7]):+.3f} ppm")
ntp = [float(s[7]) for s in src if s[0] == "^" and int(s[5], 8) > 0]
if ntp: row("INFO", f"cross-check vs {len(ntp)} network time servers: median {st.median(ntp)*1e3:+.2f} ms (spread {min(ntp)*1e3:+.1f}..{max(ntp)*1e3:+.1f} ms; PPS-vs-NTP bias, network-limited)")

rows = []
for f in sorted(glob.glob("/var/log/chrony/tracking.log")) + sorted(glob.glob("/var/log/chrony/tracking.log.1")):
    try:
        for l in open(f, errors="replace"):
            p = l.split()
            if len(p) > 6 and p[0].startswith("20") and p[2] == "uPPS":
                rows.append((dt.datetime.fromisoformat(p[0] + " " + p[1]), float(p[6])))
    except Exception: pass
rows.sort()
if not rows: row("WARN", "no uPPS history readable in /var/log/chrony")
else:
    last = rows[-1][0]; now = dt.datetime.now(dt.timezone.utc).replace(tzinfo=None)
    age = (now - last).total_seconds()
    start = last
    for i in range(len(rows) - 1, 0, -1):
        if (rows[i][0] - rows[i - 1][0]).total_seconds() > 64: break
        start = rows[i - 1][0]
    else: start = rows[0][0]
    if age > 120: row("FAIL", f"last PPS clock update was {age/60:.0f} min ago - PPS not disciplining the clock now")
    else:
        d = (last - start).total_seconds()
        row("OK" if d > 300 else "FAIR", f"continuously locked to PPS for {d/3600:.1f} h (since {start:%F %T} UTC)" + ("" if d > 300 else "  (still settling: first 5 min are noisy)"))
    # stats exclude the first 5 min after each (re)lock
    seg = []; s0 = None; prev = None
    for t, o in rows:
        if prev is None or (t - prev).total_seconds() > 64: s0 = t
        prev = t; seg.append((t, o, (t - s0).total_seconds()))
    def stats(hours):
        v = sorted(abs(o) for t, o, a in seg if a >= 300 and (last - t).total_seconds() <= hours * 3600)
        if len(v) < 20: return None
        return len(v), v[len(v)//2], v[int(.95*len(v))], v[-1]
    for h, name in ((1, "last hour"), (24, "last 24 h"), (24*7, "last week")):
        r = stats(h)
        if r: row("OK" if r[2] < 10e-6 else ("FAIR" if r[2] < 50e-6 else "WARN"), f"PPS clock offset, {name}: median {r[1]*1e6:.2f} us, 95% within {r[2]*1e6:.1f} us, worst {r[3]*1e6:.1f} us  (n={r[0]})")
        else: row("INFO", f"PPS clock offset, {name}: not enough settled data")
PY

    # --------------------------------------------------------------- antenna
    sec "Antenna"
    if [ "$ANT" != 1 ]; then row INFO "skipped (--no-antenna)"
    elif [ "$GPSD_UP" != 1 ]; then row WARN "gpsd not running; skipped"
    else
        gpsctl --ship '$CDCMD,33,1*7C\r\n' "$DEV" >/dev/null 2>&1; ANT_ON=1
        timeout 14 gpspipe -r -x 7 >"$TMP/raw.txt" 2>/dev/null
        gpsctl --ship '$CDCMD,33,0*7D\r\n' "$DEV" >/dev/null 2>&1; ANT_ON=0
        v="$(grep -aoE '\$PCD,11,[0-9]' "$TMP/raw.txt" | tail -1 | awk -F, '{print $3}')"
        case "$v" in
            2) row OK   "module reports: using the EXTERNAL active antenna" ;;
            1) row WARN "module reports: using the INTERNAL patch antenna (external not detected: needs an ACTIVE antenna drawing >=4 mA)" ;;
            3) row FAIL "module reports: external antenna feed is SHORTED (current limited ~28 mA) - check cable/connector" ;;
            *) row WARN "no antenna report received (device busy, or module did not answer)" ;;
        esac
        row INFO "status message switched back off"
    fi

    # ----------------------------------------------------------------- power
    sec "Power and supply"
    if command -v vcgencmd >/dev/null 2>&1; then
        th="$(vcgencmd get_throttled 2>/dev/null | cut -d= -f2)"
        if [ -n "$th" ]; then
            n=$((th))
            if [ "$n" -eq 0 ]; then row OK "no under-voltage or throttling since boot (get_throttled=$th)"
            else
                msg=""
                [ $((n & 0x1)) -ne 0 ] && msg="$msg under-voltage-NOW"
                [ $((n & 0x4)) -ne 0 ] && msg="$msg throttled-NOW"
                [ $((n & 0x10000)) -ne 0 ] && msg="$msg under-voltage-occurred"
                [ $((n & 0x40000)) -ne 0 ] && msg="$msg throttling-occurred"
                [ $((n & 0x80000)) -ne 0 ] && msg="$msg temp-limit-occurred"
                row WARN "get_throttled=$th:$msg"
            fi
        fi
        vcgencmd pmic_read_adc 2>/dev/null | python3 -I -c '
import sys, re
cur, vol = {}, {}
for l in sys.stdin:
    m = re.match(r"\s*(\w+)_([AV]) \w+\(\d+\)=([-0-9.]+)[AV]", l)
    if m: (cur if m.group(2) == "A" else vol)[m.group(1)] = float(m.group(3))
v5 = vol.get("EXT5V")
if v5 is not None:
    print(("[OK]" if v5 >= 4.75 else "[WARN]") + f" Pi 5V supply input: {v5:.2f} V  (under-voltage flag below ~4.63 V)")
tot = sum(vol[k] * cur[k] for k in cur if k in vol)
print(f"[INFO] Pi board power estimate from PMIC rails: ~{tot:.1f} W  (SoC/RAM/etc.; does NOT include USB devices such as the GPS board)")
' 2>/dev/null
        row INFO "SoC temperature: $(vcgencmd measure_temp 2>/dev/null | cut -d= -f2)"
    else row INFO "vcgencmd not available"; fi
    for d in /sys/bus/usb/devices/*; do
        if [ -r "$d/idVendor" ] && [ "$(cat "$d/idVendor")" = 10c4 ]; then
            row INFO "USB bridge $(cat "$d/product" 2>/dev/null): descriptor MaxPower $(cat "$d/bMaxPower" 2>/dev/null) (what it REQUESTS from the port, not what it draws)"
        fi
    done
    row INFO "GPS board current is not measurable by the Pi. Datasheet: module ~20 mA tracking / 25 mA acquisition @3.3 V; external active antenna 4-20 mA (module limit ~28 mA)."
    row INFO "To measure the real draw use an inline USB power meter, or an INA219/INA226 sensor on the 5 V line (read over I2C)."
}

report 2>&1 | tee "$OUT" | paint

problems="$(grep -E '^\[(WARN|FAIL)\]' "$OUT" || true)"
{
    printf '\n== Summary ==\n'
    if [ -z "$problems" ]; then echo "[OK] no warnings or failures"
    else
        nf="$(grep -c '^\[FAIL\]' <<<"$problems" || true)"; nw="$(grep -c '^\[WARN\]' <<<"$problems" || true)"
        echo "[INFO] $nf failure(s), $nw warning(s):"; echo "$problems"
    fi
    nfair="$(grep -c '^\[FAIR\]' "$OUT" || true)"
    [ "${nfair:-0}" -gt 0 ] && echo "[FAIR] $nfair intermediate reading(s) (yellow [FAIR] lines above) - acceptable, not counted as problems"
} | paint

if grep -q '^\[FAIL\]' "$OUT"; then exit 2; elif grep -q '^\[WARN\]' "$OUT"; then exit 1; fi
exit 0
