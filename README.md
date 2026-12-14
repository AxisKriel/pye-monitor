# pyemon

Lightweight system and per-process telemetry collector for Linux edge gateways,
written in pure Bash. Built to measure the CPU, memory, I/O and estimated energy
cost of a long-running Python process (CPython or a compiled build, e.g.
Nuitka) on resource-constrained devices.

Developed and validated on the Elastel EG410 (Raspberry Pi CM4, aarch64,
Debian 11, 4 cores, `HZ=100`). It reads only `/proc` and `/sys`, so it needs no
Python, no `sysstat` and no packages beyond coreutils, `awk` and `procps`.

Analysis of the CSVs it produces lives in a companion project:
[pye-analysis](https://github.com/AxisKriel/pye-analysis).

## Install

On the gateway, as root (or with passwordless `sudo`):

```bash
git clone https://github.com/AxisKriel/pye-monitor.git
cd pye-monitor
PROCESS_MATCH="path/to/your/app.py" bash install_pyemon.sh
```

The installer copies `pyemon.sh` to `/usr/local/bin/pyemon`, installs
`pyemon.service`, writes any overrides into a systemd drop-in and starts the
service. It prompts for nothing and is safe to call from another install script.
See the header of `install_pyemon.sh` for every option.

Check it is running:

```bash
systemctl status pyemon
tail -f /var/log/telemetry/monitor.log
```

`pyestat.sh [PROCESS_MATCH]` prints the same metrics live in the terminal. It is
read-only and safe to run alongside the service.

## Configuration

Set through the `Environment=` lines of `pyemon.service` (or a drop-in). The unit
overrides the script's own defaults, so read the unit to know what a device does.

| Variable | Unit default | Meaning |
|---|---|---|
| `INTERVAL` | `30` | sample period, seconds |
| `LOG_DIR` | `/var/log/telemetry` | output directory |
| `MAX_LINES` | `17280` | rows per CSV before rotation (6 days at 30 s) |
| `PROCESS_MATCH` | `firmware/app/run.py` | `pgrep -f` pattern for the monitored process |
| `KEEP_DAYS` | `60` | CSV retention |
| `GATEWAY_ID` | hostname | id written into every row |
| `PROCESS_EXCLUDE_COMM` | shells, cron, sudo… | `comm` names never chosen as the target |

## Output

Two CSVs per day in `LOG_DIR`:

- `system_YYYYMMDD.csv` — 27 columns: total and per-core CPU %, memory, swap,
  temperature, voltage alarm, load averages, free disk, modelled power and
  energy, and `gap_flag`.
- `process_YYYYMMDD.csv` — 22 columns: PID, state, CPU %, RSS/VSZ/swap,
  threads, and totals plus deltas for I/O bytes, voluntary and involuntary
  context switches, and minor and major page faults.

The exact columns are declared in `SYS_HDR` / `PROC_HDR` at the top of
`pyemon.sh`. The full schema, the cleaning rules and the KPI definitions are in
[`pye_agent_brief.md`](https://github.com/AxisKriel/pye-analysis/blob/master/pye_agent_brief.md)
in pye-analysis.

## Design notes

- **Rows are written atomically** (one `printf` into a variable, one append), so
  a `SIGTERM` mid-write cannot leave a partial or NUL-corrupted row.
- **CPU % is jiffy-delta based.** The first sample after a gap is inflated and is
  flagged `gap_flag=1` (gap > 2 × `INTERVAL`) rather than dropped. Delta counters
  reset when the target PID changes, so a restart never produces a bogus delta.
- **Samples sit on a shared wall-clock grid**: the loop sleeps to the next
  `INTERVAL` boundary (+200 ms), so gateways are directly comparable.
- **Wrapper processes are excluded** from PID selection (`PROCESS_EXCLUDE_COMM`);
  the highest surviving PID wins.
- **Every value feeding Bash arithmetic is sanitised**, and large counters are
  printed with `printf "%.0f"`, so long uptimes cannot kill the collector or
  silently zero the CPU columns.
- **Power is a model, not a measurement**: `P(mW) = 2000 + (cpu_all_pct / 100) × 3000`,
  i.e. 2 W idle to 5 W at full load. Energy columns integrate that model and reset on every
  service start. Adjust the constants for other hardware.
- Per-core CPU is fixed to `cpu0..cpu3` (`NUM_CPUS=4`).

## Other hardware

Run `eg410_discover.sh` once on a new device. It is a read-only POSIX `sh` probe
that lists the available tools, `/proc` files and hwmon/thermal sensors, so you
can confirm the paths pyemon assumes before deploying it.

## Repository layout

| Path | Contents |
|---|---|
| `pyemon.sh` | the collector (current version, v1.5) |
| `pyemon.service`, `install_pyemon.sh` | systemd unit and installer |
| `pyestat.sh` | live terminal view |
| `eg410_discover.sh` | hardware probe |
| `versions/` | frozen earlier releases; each banner lists its changes |
| `legacy/` | the first, cron + `pidstat` collector, kept for older data |

## License

MIT, see [LICENSE](LICENSE).
