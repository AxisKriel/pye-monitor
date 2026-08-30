#!/bin/bash
# =============================================================
# EG410 System + Process Telemetry Monitor v1.2
# Platform : Raspberry Pi Compute Module 4, Debian Bullseye
# Collects : CPU, memory, temperature, power estimate,
#            model-based energy accumulator (ΔE, Σ E, running avg),
#            + per-process metrics for python3 /firmware/app/run.py
# Outputs  : Daily rotating CSV files in LOG_DIR
# =============================================================

# ── Configuration (override via environment) ─────────────────
INTERVAL=${INTERVAL:-30}              # seconds between samples
LOG_DIR=${LOG_DIR:-"/var/log/telemetry"}
MAX_LINES=${MAX_LINES:-17280}         # rows before file rotation (~6 days @30s)
PROCESS_MATCH=${PROCESS_MATCH:-"firmware/app/run.py"}
NUM_CPUS=4
HZ=100                                # kernel tick rate (standard on ARM Linux)

# Gateway identifier — written to every CSV row so files from two
# gateways can be merged and filtered without ambiguity.
# Auto-detected from hostname; override with:  GATEWAY_ID=gw-02 pyemon
GATEWAY_ID=${GATEWAY_ID:-"$(hostname)"}

# ── Internal paths ───────────────────────────────────────────
STATE_DIR="/run/telemetry"            # tmpfs — zero eMMC wear for state files
PID_FILE="$STATE_DIR/monitor.pid"
VCGENCMD=$(command -v vcgencmd 2>/dev/null)

# ── Bootstrap ────────────────────────────────────────────────
mkdir -p "$LOG_DIR" "$STATE_DIR"
chmod 755 "$LOG_DIR"
echo $$ > "$PID_FILE"

# Graceful shutdown on SIGTERM / SIGINT
trap 'log "Monitor stopping (PID $$)."; rm -f "$PID_FILE"; exit 0' INT TERM

log() { echo "[$(date '+%Y-%m-%dT%H:%M:%S')] $*" | tee -a "$LOG_DIR/monitor.log"; }

# =============================================================
# CSV FILE MANAGEMENT
# =============================================================

SYS_HDR="timestamp,gateway_id,\
cpu_all_pct,cpu0_pct,cpu1_pct,cpu2_pct,cpu3_pct,\
mem_total_kb,mem_used_kb,mem_free_kb,mem_available_kb,\
mem_buffers_kb,mem_cached_kb,mem_used_pct,\
swap_total_kb,swap_used_kb,\
temp_celsius,volt_alarm,cpu_power_est_mw,\
load_1m,load_5m,load_15m,\
disk_free_kb,\
energy_est_delta_wh,energy_est_cumul_wh,energy_est_avg_wh"
# energy_est_delta_wh : ΔE — energy consumed in this interval (model-based, Wh)
# energy_est_cumul_wh : Σ ΔE — cumulative since service start (resets each session)
# energy_est_avg_wh   : A = Σ(ΔE)/n — running mean per interval (converges over time)

PROC_HDR="timestamp,gateway_id,\
pid,state,cpu_pct,\
mem_rss_kb,mem_vsz_kb,mem_swap_kb,mem_used_pct,threads,\
io_read_total_bytes,io_write_total_bytes,\
io_read_delta_bytes,io_write_delta_bytes"

sys_csv()  { echo "$LOG_DIR/system_$(date '+%Y%m%d').csv"; }
proc_csv() { echo "$LOG_DIR/process_$(date '+%Y%m%d').csv"; }

ensure_header() {
    local file=$1 header=$2
    [ -f "$file" ] || echo "$header" > "$file"
}

# Rotate when MAX_LINES is reached; append timestamp to old filename
maybe_rotate() {
    local file=$1 header=$2
    [ -f "$file" ] || return
    local lines
    lines=$(wc -l < "$file" 2>/dev/null || echo 0)
    if [ "$lines" -ge "$MAX_LINES" ]; then
        local rotated="${file%.csv}_rot$(date '+%H%M%S').csv.old"
        mv "$file" "$rotated"
        log "Rotated $(basename $file) → $(basename $rotated)"
    fi
}

# Clean up .old files older than KEEP_DAYS (default 14 days)
cleanup_old_logs() {
    local keep_days=${KEEP_DAYS:-14}
    find "$LOG_DIR" -name "*.csv.old" -mtime "+$keep_days" -delete 2>/dev/null
}

# =============================================================
# SYSTEM METRICS
# =============================================================

# Read /proc/stat and emit: label active_jiffies total_jiffies
_read_cpu_raw() {
    awk '
    /^cpu[0-9 ]/ {
        label = $1
        user=$2; nice=$3; sys=$4; idle=$5; iowait=$6; irq=$7; softirq=$8; steal=$9
        active = user + nice + sys + irq + softirq + steal
        total  = active + idle + iowait
        print label, active, total
    }' /proc/stat
}

save_cpu_state() {
    _read_cpu_raw > "$STATE_DIR/cpu_stat"
}

# Diff current /proc/stat against saved state → CPU% per core + aggregate
compute_cpu_pcts() {
    _read_cpu_raw | awk -v prev="$STATE_DIR/cpu_stat" '
    BEGIN {
        while ((getline line < prev) > 0) {
            split(line, a)
            pa[a[1]] = a[2]   # previous active
            pt[a[1]] = a[3]   # previous total
        }
        close(prev)
    }
    {
        label=$1; ca=$2; ct=$3
        da = ca - pa[label]
        dt = ct - pt[label]
        pct = (dt > 0) ? da/dt*100 : 0
        r[label] = sprintf("%.1f", pct)
    }
    END {
        # Emit: all cpu0 cpu1 cpu2 cpu3
        printf "%s %s %s %s %s\n",
            r["cpu"], r["cpu0"], r["cpu1"], r["cpu2"], r["cpu3"]
    }'
}

# Returns: total used free available buffers cached swap_total swap_used mem_pct
read_mem() {
    awk '
    /^MemTotal:/     { total=$2 }
    /^MemFree:/      { free=$2 }
    /^MemAvailable:/ { avail=$2 }
    /^Buffers:/      { bufs=$2 }
    /^Cached:/       { cached=$2 }
    /^SwapTotal:/    { stotal=$2 }
    /^SwapFree:/     { sfree=$2 }
    END {
        used  = total - free - bufs - cached
        sused = stotal - sfree
        pct   = (total > 0) ? sprintf("%.1f", used/total*100) : "0.0"
        printf "%d %d %d %d %d %d %d %d %s\n",
            total, used, free, avail, bufs, cached, stotal, sused, pct
    }' /proc/meminfo
}

read_temp() {
    local raw
    raw=$(cat /sys/class/hwmon/hwmon0/temp1_input 2>/dev/null \
       || cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null \
       || echo 0)
    awk "BEGIN { printf \"%.1f\", $raw / 1000 }"
}

# rpi_volt under-voltage alarm: 0 = OK, 1 = under-voltage detected
read_volt_alarm() {
    cat /sys/class/hwmon/hwmon1/in0_lcrit_alarm 2>/dev/null || echo 0
}

# CM4 empirical power model: ~2W idle, ~5W at 100% CPU load → milliwatts
estimate_power_mw() {
    awk "BEGIN { printf \"%d\", 2000 + ($1 / 100.0) * 3000 }"
}

read_load() {
    awk '{print $1, $2, $3}' /proc/loadavg
}

# Returns available kilobytes on the LOG_DIR filesystem
read_disk_free() {
    df "$LOG_DIR" 2>/dev/null | awk 'NR==2{print $4+0}' || echo 0
}

# Energy accumulator — implements ΔE = E(t) - E(t-1) from a model power source.
# Since no hardware energy counter exists on this platform, power_mw (the CM4
# CPU-based estimate) is used as the source.  Both gateways use the same model,
# so cross-gateway comparison of the resulting values is valid; absolute Wh
# figures are estimates, not measurements.
#
# Args : power_mw  interval_s  prev_cumul_wh  prev_n
# Emits: delta_wh  cumul_wh    avg_wh
#
# ΔE (Wh) = P (W) × Δt (h) = (power_mw / 1000) × (interval_s / 3600)
# cumul    = prev_cumul + ΔE
# avg A    = cumul / n          (running mean; resets to ΔE on first sample)
compute_energy() {
    awk -v p="$1" -v t="$2" -v c="$3" -v n="$4" 'BEGIN {
        delta = (p / 1000) * (t / 3600)
        cumul = c + delta
        avg   = (n > 0) ? cumul / (n + 1) : delta
        printf "%.4f %.4f %.4f\n", delta, cumul, avg
    }'
}

# =============================================================
# PER-PROCESS METRICS
# =============================================================

find_pid() {
    pgrep -f "$PROCESS_MATCH" 2>/dev/null | tail -1
}

# Save utime+stime jiffies for process
save_proc_cpu_state() {
    local pid=$1
    [ -f "/proc/$pid/stat" ] || return
    awk '{print $14+$15}' "/proc/$pid/stat" > "$STATE_DIR/proc_cpu_$pid" 2>/dev/null
}

# Compute process CPU% against saved state
# Uses interval-based calculation: delta_jiffies / (INTERVAL * HZ) * 100
compute_proc_cpu() {
    local pid=$1
    local state="$STATE_DIR/proc_cpu_$pid"
    [ -f "/proc/$pid/stat" ] || { echo "0.0"; return; }
    [ -f "$state" ] || { echo "0.0"; return; }

    local prev cur delta
    prev=$(cat "$state")
    cur=$(awk '{print $14+$15}' "/proc/$pid/stat" 2>/dev/null || echo "$prev")
    delta=$((cur - prev))
    awk "BEGIN { printf \"%.1f\", ($delta / ($INTERVAL * $HZ)) * 100 }"
}

# Returns: rss_kb vsz_kb swap_kb mem_pct
read_proc_mem() {
    local pid=$1
    local stat_file="/proc/$pid/status"
    [ -f "$stat_file" ] || { echo "0 0 0 0.0"; return; }
    awk -v total_kb="$(awk '/^MemTotal:/{print $2}' /proc/meminfo)" '
    /^VmRSS:/  { rss=$2 }
    /^VmSize:/ { vsz=$2 }
    /^VmSwap:/ { swap=$2 }
    END {
        pct = (total_kb > 0) ? sprintf("%.1f", rss/total_kb*100) : "0.0"
        printf "%d %d %d %s\n", rss, vsz, swap, pct
    }' "$stat_file"
}

read_proc_threads() {
    awk '/^Threads:/{print $2}' "/proc/$1/status" 2>/dev/null || echo 0
}

read_proc_state() {
    awk '{print $3}' "/proc/$1/stat" 2>/dev/null || echo "?"
}

# Returns: read_bytes write_bytes
read_proc_io() {
    local pid=$1
    [ -f "/proc/$pid/io" ] || { echo "0 0"; return; }
    awk '/^read_bytes:/{r=$2} /^write_bytes:/{w=$2} END{print r+0, w+0}' "/proc/$pid/io"
}

save_proc_io_state() {
    local pid=$1
    read_proc_io "$pid" > "$STATE_DIR/proc_io_$pid" 2>/dev/null
}

# Returns: read_total write_total read_delta write_delta
compute_proc_io() {
    local pid=$1
    local io_file="$STATE_DIR/proc_io_$pid"
    local cur_r cur_w prev_r=0 prev_w=0

    read cur_r cur_w <<< "$(read_proc_io $pid)"
    [ -f "$io_file" ] && read prev_r prev_w < "$io_file"

    echo "$cur_r $cur_w $((cur_r - prev_r)) $((cur_w - prev_w))"
}

# =============================================================
# MAIN LOOP
# =============================================================

log "EG410 telemetry monitor started (PID $$)"
log "Gateway ID: $GATEWAY_ID"
log "Interval  : ${INTERVAL}s"
log "Log dir   : $LOG_DIR"
log "Max rows  : $MAX_LINES per file (rotate after ~$(( MAX_LINES * INTERVAL / 86400 )) days)"
log "Process   : $PROCESS_MATCH"
[ -n "$VCGENCMD" ] && log "vcgencmd  : $VCGENCMD (voltage readings available)" \
                   || log "vcgencmd  : not found (power = model estimate only)"

# Check available disk space and warn if <200 MB free
avail_kb=$(df "$LOG_DIR" 2>/dev/null | awk 'NR==2{print $4}')
[ -n "$avail_kb" ] && [ "$avail_kb" -lt 204800 ] && \
    log "WARNING: only $((avail_kb/1024)) MB free in $LOG_DIR — consider reducing MAX_LINES"

FIRST_RUN=1
LAST_PID=""
CLEANUP_COUNTER=0

# ── Energy session accumulators (reset to zero on each service start) ──
# This implements the per-session file behaviour from the spec: cumulative
# energy always starts at 0 when pyemon starts and grows throughout the run.
ENERGY_CUMUL_WH="0"
ENERGY_N=0

while true; do

    TARGET_PID=$(find_pid)

    # ── First iteration: capture baseline, then wait ────────
    if [ "$FIRST_RUN" -eq 1 ]; then
        log "Capturing baseline — first data row will appear after ${INTERVAL}s"
        save_cpu_state
        if [ -n "$TARGET_PID" ]; then
            save_proc_cpu_state "$TARGET_PID"
            save_proc_io_state  "$TARGET_PID"
            log "Target process found: PID $TARGET_PID"
        else
            log "WARNING: target process '$PROCESS_MATCH' not running at startup"
        fi
        FIRST_RUN=0
        LAST_PID="$TARGET_PID"
        sleep "$INTERVAL"
        continue
    fi

    # ── Detect process restart — reset state ────────────────
    if [ "$TARGET_PID" != "$LAST_PID" ]; then
        log "Process PID changed: '${LAST_PID:-none}' → '${TARGET_PID:-not found}'"
        if [ -n "$TARGET_PID" ]; then
            save_proc_cpu_state "$TARGET_PID"
            save_proc_io_state  "$TARGET_PID"
        fi
        LAST_PID="$TARGET_PID"
        save_cpu_state
        sleep "$INTERVAL"
        continue
    fi

    TS=$(date '+%Y-%m-%dT%H:%M:%S')

    # ── Collect system metrics ───────────────────────────────
    read CPU_ALL CPU0 CPU1 CPU2 CPU3 <<< "$(compute_cpu_pcts)"
    read MEM_TOTAL MEM_USED MEM_FREE MEM_AVAIL MEM_BUFS MEM_CACHED \
         SWAP_TOTAL SWAP_USED MEM_PCT <<< "$(read_mem)"
    TEMP=$(read_temp)
    VOLT_ALARM=$(read_volt_alarm)
    POWER_EST=$(estimate_power_mw "$CPU_ALL")
    read LOAD1 LOAD5 LOAD15 <<< "$(read_load)"
    DISK_FREE=$(read_disk_free)

    # Energy: ΔE for this interval, running cumulative, running average
    read ENERGY_DELTA_WH ENERGY_CUMUL_WH ENERGY_AVG_WH <<< \
        "$(compute_energy "$POWER_EST" "$INTERVAL" "$ENERGY_CUMUL_WH" "$ENERGY_N")"
    ENERGY_N=$((ENERGY_N + 1))

    # ── Write system CSV row ─────────────────────────────────
    SYS_FILE=$(sys_csv)
    maybe_rotate "$SYS_FILE" "$SYS_HDR"
    ensure_header "$SYS_FILE" "$SYS_HDR"
    printf "%s,%s,%s,%s,%s,%s,%s,%d,%d,%d,%d,%d,%d,%s,%d,%d,%s,%s,%d,%s,%s,%s,%d,%s,%s,%s\n" \
        "$TS" "$GATEWAY_ID" \
        "$CPU_ALL" "$CPU0" "$CPU1" "$CPU2" "$CPU3" \
        "$MEM_TOTAL" "$MEM_USED" "$MEM_FREE" "$MEM_AVAIL" \
        "$MEM_BUFS" "$MEM_CACHED" "$MEM_PCT" \
        "$SWAP_TOTAL" "$SWAP_USED" \
        "$TEMP" "$VOLT_ALARM" "$POWER_EST" \
        "$LOAD1" "$LOAD5" "$LOAD15" \
        "$DISK_FREE" \
        "$ENERGY_DELTA_WH" "$ENERGY_CUMUL_WH" "$ENERGY_AVG_WH" >> "$SYS_FILE"

    # ── Collect process metrics ──────────────────────────────
    PROC_FILE=$(proc_csv)
    maybe_rotate "$PROC_FILE" "$PROC_HDR"
    ensure_header "$PROC_FILE" "$PROC_HDR"

    if [ -n "$TARGET_PID" ] && [ -d "/proc/$TARGET_PID" ]; then
        PROC_CPU=$(compute_proc_cpu "$TARGET_PID")
        read PROC_RSS PROC_VSZ PROC_SWAP PROC_MPCT <<< "$(read_proc_mem $TARGET_PID)"
        PROC_THREADS=$(read_proc_threads "$TARGET_PID")
        PROC_STATE=$(read_proc_state "$TARGET_PID")
        read IO_R_TOT IO_W_TOT IO_R_DELTA IO_W_DELTA <<< "$(compute_proc_io $TARGET_PID)"

        printf "%s,%s,%d,%s,%s,%d,%d,%d,%s,%d,%d,%d,%d,%d\n" \
            "$TS" "$GATEWAY_ID" \
            "$TARGET_PID" "$PROC_STATE" "$PROC_CPU" \
            "$PROC_RSS" "$PROC_VSZ" "$PROC_SWAP" "$PROC_MPCT" \
            "$PROC_THREADS" \
            "$IO_R_TOT" "$IO_W_TOT" "$IO_R_DELTA" "$IO_W_DELTA" >> "$PROC_FILE"

        # Update process state for next iteration
        save_proc_cpu_state "$TARGET_PID"
        save_proc_io_state  "$TARGET_PID"
    else
        printf "%s,%s,,%s,not_found,0.0,0,0,0,0.0,0,0,0,0\n" "$TS" "$GATEWAY_ID" "?" >> "$PROC_FILE"
        [ -z "$TARGET_PID" ] && log "WARNING: '$PROCESS_MATCH' not running"
    fi

    # ── Update CPU state for next iteration ─────────────────
    save_cpu_state

    # ── Periodic log cleanup (every ~24h) ───────────────────
    CLEANUP_COUNTER=$((CLEANUP_COUNTER + 1))
    if [ $((CLEANUP_COUNTER * INTERVAL)) -ge 86400 ]; then
        cleanup_old_logs
        CLEANUP_COUNTER=0
    fi

    sleep "$INTERVAL"
done
