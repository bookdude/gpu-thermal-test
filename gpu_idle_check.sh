#!/usr/bin/env bash
# ============================================================================
# gpu_idle_check.sh — FAST idle thermal outlier scan (no load, ~15s).
# Samples every GPU at rest a few times and flags any GPU running hotter than
# its siblings — the 'idle-hot' cooling/contact defect (e.g. a GPU sitting
# ~20C above the pack with zero utilization). No stress, safe to run anytime.
#
# Usage:  ./gpu_idle_check.sh
# Report: <this folder>/gpu-idle-<host>-<timestamp>.txt
# ============================================================================
set -u
BASE_DIR="$(cd "$(dirname "$0")" && pwd)"
HOST="$(hostname)"
REPORT="${BASE_DIR}/gpu-idle-${HOST}-$(date +%Y%m%d-%H%M%S).txt"
OUTLIER_C="${OUTLIER_C:-15}"      # flag GPUs this many C above the median
SAMPLES="${SAMPLES:-5}"
emit(){ printf '%s\n' "$*" | tee -a "$REPORT"; }
command -v nvidia-smi >/dev/null 2>&1 || { echo "nvidia-smi not found"; exit 1; }

: > "$REPORT"
emit "===== GPU IDLE THERMAL SCAN ====="
emit " Host: $HOST    Date: $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
emit " (averaging ${SAMPLES} samples per GPU)"
emit ""

TMP="$(mktemp)"
for s in $(seq 1 "$SAMPLES"); do
  nvidia-smi --query-gpu=index,temperature.gpu,temperature.memory,power.draw,utilization.gpu \
      --format=csv,noheader,nounits >> "$TMP"
  sleep 2
done
# average per GPU
avg="$(awk -F', *' '{t[$1]+=$2; m[$1]+=$3; p[$1]+=$4; u[$1]+=$5; n[$1]++}
   END{for(g in n) printf "%d %.0f %.0f %.0f %.0f\n", g, t[g]/n[g], m[g]/n[g], p[g]/n[g], u[g]/n[g]}' "$TMP" | sort -n)"
# A GPU is only "idle" if util<=5% AND power<=150W; loaded GPUs are excluded from
# the outlier math and flag (a hot BUSY GPU is not an idle-cooling defect).
IDLE_PWR_W="${IDLE_PWR_W:-150}"; IDLE_UTIL="${IDLE_UTIL:-5}"
MEDIAN="$(echo "$avg" | awk -v pw="$IDLE_PWR_W" -v uu="$IDLE_UTIL" '$4<=pw && $5<=uu{print $2}' | \
    sort -n | awk '{a[NR]=$1} END{if(NR==0){print "NA"}else print (NR%2)?a[(NR+1)/2]:int((a[NR/2]+a[NR/2+1])/2)}')"

emit "$(printf ' %-4s %-9s %-9s %-8s %-6s %s' GPU EdgeTemp HBMTemp Power Util Note)"
FLAG=""
while read -r g t mt p u; do
  if [ "$p" -gt "$IDLE_PWR_W" ] || [ "$u" -gt "$IDLE_UTIL" ]; then
    note="(under load ${u}%/${p}W — not an idle reading, skipped)"
  elif [ "$MEDIAN" = "NA" ]; then
    note="(no idle baseline — all GPUs busy)"
  elif [ "$(( t - MEDIAN ))" -ge "$OUTLIER_C" ]; then
    note="*** OUTLIER +$(( t - MEDIAN ))C vs idle median ${MEDIAN}C -> cooling/contact suspect ***"
    FLAG="${FLAG}${g} "
  else
    note="ok"
  fi
  emit "$(printf ' %-4s %-9s %-9s %-8s %-6s %s' "$g" "${t}C" "${mt}C" "${p}W" "${u}%" "$note")"
done <<< "$avg"
emit ""
emit " Median IDLE edge temp: ${MEDIAN}C  (GPUs under load excluded)"
if [ -n "$FLAG" ]; then
  emit " RESULT: idle-hot outlier GPU(s): ${FLAG}-> run 'sudo ./gpu_test.sh ${FLAG}' for a full stress test."
else
  emit " RESULT: no idle thermal outliers among idle GPUs (within ${OUTLIER_C}C of median)."
fi
rm -f "$TMP"
echo "Report: $REPORT"
