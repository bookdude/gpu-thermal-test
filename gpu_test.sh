#!/usr/bin/env bash
# ============================================================================
# gpu_test.sh — Independently stress-test each GPU and emit a readable report.
#
# Isolates ONE GPU at a time, drives a sustained thermal/power stress on just
# that GPU (dcgmi diag), monitors its temperature/power/throttle live, and
# flags the two real defect signatures we've observed in the field:
#     * idle-hot     : GPU sits much hotter than its siblings with no load
#     * load-throttle: GPU thermally throttles under load at a low edge temp
#                      and/or cannot reach full power (poor cold-plate contact)
#
# Usage:
#     sudo ./gpu_test.sh                 # test ALL GPUs (thorough; ~5-6 min/GPU)
#     sudo ./gpu_test.sh 6 7             # test only GPUs 6 and 7
#     sudo DIAG_RUN=2 ./gpu_test.sh      # faster, lighter dcgmi run level
#     sudo DIAG_RUN=targeted_power,targeted_stress ./gpu_test.sh   # thermal only
#
# Report is written to:  <this folder>/gpu-report-<host>-<timestamp>.txt
# ============================================================================
set -u

# --- locate this script's folder (handles spaces in the path) ---
BASE_DIR="$(cd "$(dirname "$0")" && pwd)"
TS="$(date +%Y%m%d-%H%M%S)"
HOST="$(hostname)"
REPORT="${BASE_DIR}/gpu-report-${HOST}-${TS}.txt"
WORK="${BASE_DIR}/.work-${TS}"
mkdir -p "$WORK"

# --- tunables (override via env) ---
DIAG_RUN="${DIAG_RUN:-3}"                 # dcgmi diag run level/tests (3 = full stress+thermal)
IDLE_OUTLIER_C="${IDLE_OUTLIER_C:-15}"    # flag a GPU idling this many C above the fleet median
MIN_STRESS_POWER_W="${MIN_STRESS_POWER_W:-500}"   # a healthy H200 should exceed this under stress
THROTTLE_TEMP_C="${THROTTLE_TEMP_C:-80}"  # thermal throttle BELOW this edge temp = suspicious

line(){ printf '%s\n' "============================================================================"; }
emit(){ printf '%s\n' "$*" | tee -a "$REPORT"; }

# --- preflight ---
command -v nvidia-smi >/dev/null 2>&1 || { echo "nvidia-smi not found — aborting."; exit 1; }
HAVE_DCGMI=no; command -v dcgmi >/dev/null 2>&1 && HAVE_DCGMI=yes
[ "$(id -u)" -eq 0 ] || echo "NOTE: not running as root — dcgmi stress may be limited. Re-run with sudo." >&2

# --- which GPUs ---
if [ "$#" -gt 0 ]; then GPUS="$*"
else GPUS="$(nvidia-smi --query-gpu=index --format=csv,noheader | tr '\n' ' ')"; fi

# --- header ---
: > "$REPORT"
emit "$(line)"
emit " GPU INDEPENDENT TEST REPORT"
emit "$(line)"
emit " Host:     $HOST"
emit " Date:     $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
emit " Driver:   $(nvidia-smi --query-gpu=driver_version --format=csv,noheader | head -1)"
emit " GPUs:     $(nvidia-smi -L | wc -l) x $(nvidia-smi --query-gpu=name --format=csv,noheader | head -1)"
emit " Stress:   dcgmi diag -r ${DIAG_RUN}  (per-GPU isolated)  [dcgmi=${HAVE_DCGMI}]"
emit " Testing:  GPUs [ ${GPUS}]"
emit "$(line)"

# ============================================================================
# 1) IDLE BASELINE  — catches the 'idle-hot' defect (poor contact at rest)
# ============================================================================
emit ""
emit "--- IDLE BASELINE (all GPUs, no load) ---"
nvidia-smi --query-gpu=index,temperature.gpu,temperature.memory,power.draw,utilization.gpu \
    --format=csv,noheader,nounits > "$WORK/idle.csv"
# median over IDLE GPUs only (util<=5%, power<=150W) — a hot BUSY GPU is not an idle defect
IDLE_PWR_W="${IDLE_PWR_W:-150}"; IDLE_UTIL="${IDLE_UTIL:-5}"
MEDIAN="$(awk -F', *' -v pw="$IDLE_PWR_W" -v uu="$IDLE_UTIL" '$4<=pw && $5<=uu{print $2}' "$WORK/idle.csv" | \
    sort -n | awk '{a[NR]=$1} END{if(NR==0){print "NA"}else print (NR%2)?a[(NR+1)/2]:int((a[NR/2]+a[NR/2+1])/2)}')"
emit "$(printf ' %-4s %-9s %-9s %-8s %-6s %s' GPU EdgeTemp HBMTemp Power Util Note)"
while IFS=', ' read -r idx t mt p u; do
  if [ "$p" -gt "$IDLE_PWR_W" ] || [ "$u" -gt "$IDLE_UTIL" ]; then
    note="(under load ${u}%/${p}W — not an idle reading)"
  elif [ "$MEDIAN" = "NA" ]; then
    note="(no idle baseline — GPUs busy)"
  elif [ "$(( t - MEDIAN ))" -ge "$IDLE_OUTLIER_C" ]; then
    note="*** HOT AT IDLE (+$(( t - MEDIAN ))C vs median ${MEDIAN}C) -> check cooling/contact ***"
  else
    note="ok"
  fi
  emit "$(printf ' %-4s %-9s %-9s %-8s %-6s %s' "$idx" "${t}C" "${mt}C" "${p}W" "${u}%" "$note")"
done < "$WORK/idle.csv"
emit " Fleet median IDLE edge temp: ${MEDIAN}C  (busy GPUs excluded; flag threshold: +${IDLE_OUTLIER_C}C)"

# ============================================================================
# 2) PER-GPU ISOLATED STRESS — catches the 'load-throttle' defect
# ============================================================================
emit ""
emit "--- PER-GPU ISOLATED STRESS (one GPU at a time) ---"
SUMMARY="$WORK/summary.tsv"; : > "$SUMMARY"

for G in $GPUS; do
  MON="$WORK/mon-g${G}.csv"; DIAG="$WORK/diag-g${G}.txt"
  emit ""
  emit " >>> GPU ${G}: loading in isolation ($(date '+%H:%M:%S')) ..."

  # live monitor of THIS gpu only
  ( while :; do
      nvidia-smi --query-gpu=index,temperature.gpu,temperature.memory,power.draw,utilization.gpu,clocks_throttle_reasons.hw_thermal_slowdown,clocks_throttle_reasons.sw_thermal_slowdown \
          -i "$G" --format=csv,noheader,nounits
      sleep 1
    done ) > "$MON" 2>/dev/null &
  MP=$!

  if [ "$HAVE_DCGMI" = yes ]; then
    dcgmi diag -r "$DIAG_RUN" -i "$G" > "$DIAG" 2>&1
  else
    echo "dcgmi unavailable — cannot generate load on GPU ${G}" > "$DIAG"
  fi

  kill "$MP" 2>/dev/null; wait "$MP" 2>/dev/null

  # parse the live monitor: peak temp/power + did a thermal-slowdown bit ever assert
  read -r MAXT MAXP MAXMT THR <<EOF
$(awk -F', *' '
   {t=$2+0; mt=$3+0; p=$4+0;
    if(t>maxt)maxt=t; if(mt>maxmt)maxmt=mt; if(p>maxp)maxp=p;
    if($6=="Active"||$7=="Active")thr=1}
   END{printf "%d %d %d %d", maxt+0, maxp+0, maxmt+0, thr+0}' "$MON")
EOF

  DFAIL="$(grep -c "GPU${G}: Fail" "$DIAG" 2>/dev/null || echo 0)"

  # verdict
  VERDICT="PASS"; REASONS=""
  if [ "${THR:-0}" -eq 1 ] && [ "${MAXT:-0}" -lt "$THROTTLE_TEMP_C" ]; then
    VERDICT="FAIL"; REASONS="thermal throttle at only ${MAXT}C edge (< ${THROTTLE_TEMP_C}C)"
  fi
  if [ "${MAXP:-0}" -lt "$MIN_STRESS_POWER_W" ] && [ "${MAXP:-0}" -gt 0 ]; then
    VERDICT="FAIL"; REASONS="${REASONS:+$REASONS; }power capped at ${MAXP}W (< ${MIN_STRESS_POWER_W}W target)"
  fi
  if [ "${DFAIL:-0}" -gt 0 ]; then
    VERDICT="FAIL"; REASONS="${REASONS:+$REASONS; }dcgmi reported ${DFAIL} failing test(s)"
  fi
  [ -z "$REASONS" ] && REASONS="reached ${MAXP}W / ${MAXT}C edge, no thermal throttle"

  emit "$(printf ' [GPU %s] .......... %s' "$G" "$VERDICT")"
  emit "$(printf '    max_power=%sW  max_edge=%sC  max_hbm=%sC  thermal_throttle=%s' \
        "$MAXP" "$MAXT" "$MAXMT" "$([ "${THR:-0}" -eq 1 ] && echo YES || echo no)")"
  emit "    -> ${REASONS}"
  grep -iE "Warning: GPU${G}|GPU${G}: Fail" "$DIAG" 2>/dev/null | sed 's/[[:space:]]\{2,\}/ /g; s/^/    | /' | head -6 | tee -a "$REPORT"

  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$G" "$MAXP" "$MAXT" "$MAXMT" \
    "$([ "${THR:-0}" -eq 1 ] && echo YES || echo no)" "$VERDICT" >> "$SUMMARY"
done

# ============================================================================
# 3) SUMMARY
# ============================================================================
emit ""
emit "$(line)"
emit " SUMMARY"
emit "$(line)"
emit "$(printf ' %-4s %-11s %-11s %-9s %-11s %s' GPU StressPwr StressTemp HBMTemp Throttled VERDICT)"
while IFS=$'\t' read -r g p t mt thr v; do
  emit "$(printf ' %-4s %-11s %-11s %-9s %-11s %s' "$g" "${p}W" "${t}C" "${mt}C" "$thr" "$v")"
done < "$SUMMARY"
emit "$(line)"
FAILS="$(awk -F'\t' '$6=="FAIL"{print $1}' "$SUMMARY" | tr '\n' ' ')"
if [ -n "$FAILS" ]; then
  emit " RESULT: GPU(s) needing attention: ${FAILS}"
  emit "         Symptom  = thermal throttle under load at low edge temp, and/or power shortfall."
  emit "         Likely   = cold-plate/heatsink seating, thermal paste/pad, or coolant flow on that board."
  emit "         Action   = reseat the cooling on the flagged GPU(s) and re-run this test."
else
  emit " RESULT: All tested GPUs PASSED — full power reached, no abnormal thermal throttle."
fi
emit "$(line)"
emit " Report saved: $REPORT"
echo
echo "Done. Human-readable report: $REPORT"
