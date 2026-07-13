# gpu-thermal-test

Independently stress-test each NVIDIA datacenter GPU in a server and get a
human-readable pass/fail report. Built to catch **thermal-contact defects** —
a single GPU with a poorly seated cold-plate, bad paste/pad, or restricted
coolant flow — that whole-node burn-ins can mask or misattribute.

The key idea: **test one GPU at a time, in isolation.** A node-wide burn-in
that stops on "GPU N thermal throttling" tells you little — you can't tell a
genuinely bad board from a tooling false-positive, and you can't tell which
GPU is actually at fault. These scripts load each GPU on its own, watch its
real throttle bits and power ceiling, and give a per-GPU verdict.

## The two defect signatures it detects

- **idle-hot** — a GPU sits much hotter than its siblings at rest, drawing the
  same idle power with zero utilization. Caught by `gpu_idle_check.sh` in ~15s.
- **load-throttle** — a GPU thermally throttles under sustained load at a *low*
  edge temperature and/or can't reach full power, while its siblings hold full
  power at a normal temperature. Caught by `gpu_test.sh`. This is the tell for
  a hotspot the edge sensor can't see — i.e. poor die-to-coldplate contact.

## Requirements

- `nvidia-smi` (NVIDIA driver)
- [NVIDIA DCGM](https://developer.nvidia.com/dcgm) — `dcgmi` with `nv-hostengine`
  running (used as the per-GPU load generator via `dcgmi diag`)
- `bash`, `awk`, `sort` (standard)
- Run as root (`sudo`) so `dcgmi diag` can drive the stress tests

## Usage

```bash
# fast idle-outlier scan (~15s, no load) — flags idle-hot GPUs
sudo ./gpu_idle_check.sh

# full per-GPU isolated stress + report (thorough; several minutes per GPU)
sudo ./gpu_test.sh

# test only specific GPUs
sudo ./gpu_test.sh 6 7

# lighter/faster dcgmi run level
sudo DIAG_RUN=2 ./gpu_test.sh
```

Reports are written next to the scripts as `gpu-report-<host>-<timestamp>.txt`
and `gpu-idle-<host>-<timestamp>.txt`.

## What the report contains

`gpu_test.sh` produces three sections:

1. **Idle baseline** — per-GPU edge/HBM temp and power at rest, with idle-hot
   outliers flagged. GPUs that are busy at scan time are excluded from the
   outlier math (a hot *busy* GPU isn't an idle defect).
2. **Per-GPU isolated stress** — each GPU is loaded on its own; the report
   shows max power, max temp, whether a thermal-slowdown bit ever asserted, and
   any `dcgmi` warnings, with a per-GPU PASS/FAIL verdict.
3. **Summary** — a table plus a plain-English result, e.g. which GPUs need
   attention and the likely cause.

### Example summary (anonymized)

```
 SUMMARY
============================================================================
 GPU  StressPwr   StressTemp  HBMTemp   Throttled   VERDICT
 0    699W        69C         52C       no          PASS
 6    433W        60C         55C       YES         FAIL
============================================================================
 RESULT: GPU(s) needing attention: 6
         Symptom  = thermal throttle under load at low edge temp, and/or power shortfall.
         Likely   = cold-plate/heatsink seating, thermal paste/pad, or coolant flow on that board.
         Action   = reseat the cooling on the flagged GPU(s) and re-run this test.
```

A healthy GPU reaches its full power cap at a normal edge temperature with no
thermal throttle. A GPU that throttles at a low edge temperature and can't
reach full power — while a sibling on the *same node and cooling* passes — is a
board-level thermal-contact fault, not a chassis cooling limit.

## Tunables (environment variables)

| Var | Default | Meaning |
|---|---|---|
| `DIAG_RUN` | `3` | `dcgmi diag` run level (or comma list of test names) |
| `IDLE_OUTLIER_C` | `15` | flag a GPU idling this many °C above the idle median |
| `MIN_STRESS_POWER_W` | `500` | GPU must exceed this under stress to pass |
| `THROTTLE_TEMP_C` | `80` | thermal throttle *below* this edge temp = suspect |
| `IDLE_PWR_W` / `IDLE_UTIL` | `150` / `5` | thresholds for treating a GPU as "idle" |

## Notes

- Defaults are tuned for 700W-class SXM parts (H100/H200); adjust
  `MIN_STRESS_POWER_W` for other GPUs.
- `dcgmi diag -r 3` runs the full stress suite (targeted power, targeted
  stress, memory bandwidth, PCIe, memory, etc.) and takes several minutes per
  GPU. Use `DIAG_RUN=2` for a quicker pass.

## License

MIT
