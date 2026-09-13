#!/bin/bash
# =============================================================
# pyemon — EG410 system & process telemetry collector  v1.4
#
# Changes from v1.3
#   * fix: integer-format /proc/[pid]/io and /proc/[pid]/status counters
#     in awk with printf "%d" instead of bare print. Once a counter grew
#     past INT_MAX, mawk fell back to OFMT (%.6g) and emitted scientific
#     notation (e.g. 5.51075e+11), which made the bash arithmetic on the
#     next line abort the collector:
#       "line 273: 5.51075e+11: syntax error: invalid arithmetic operator"
#     Affected io_write/io_read totals first (~9 days of uptime on a
#     write-heavy firmware) and would have hit the context-switch
#     counters later.
#
# Changes from v1.2
#   + gap_flag column in system CSV (1 = first sample after a gap
#     longer than 2×INTERVAL; CPU figures for that row are unreliable)
#   + context switches in process CSV: voluntary + nonvoluntary,
#     lifetime totals and per-interval deltas (from /proc/[pid]/status)
#   + page faults in process CSV: minor + major, totals + deltas
#     (from /proc/[pid]/stat fields 10 and 12)
#   + atomic CSV writes: row built into a variable, written with a
#     single echo call — eliminates NUL-byte corruption on SIGTERM
#   + delta counters reset when tracked PID changes between samples
#
# System CSV : 27 columns
# Process CSV: 22 columns
# =============================================================

# ── Configuration ────────────────────────────────────────────
INTERVAL=${INTERVAL:-30}
LOG_DIR=${LOG_DIR:-"/var/log/telemetry"}
MAX_LINES=${MAX_LINES:-17280}           # 17280 × 30 s = 6 days per file
PROCESS_MATCH=${PROCESS_MATCH:-"firmware/app/run.py"}
GATEWAY_ID=${GATEWAY_ID:-"$(hostname)"}
KEEP_DAYS=${KEEP_DAYS:-14}
NUM_CPUS=4
HZ=100

LOG_FILE="$LOG_DIR/monitor.log"

# ── CSV headers ──────────────────────────────────────────────
# System: 27 columns
SYS_HDR="timestamp,gateway_id,\
cpu_all_pct,cpu0_pct,cpu1_pct,cpu2_pct,cpu3_pct,\
mem_total_kb,mem_used_kb,mem_free_kb,mem_available_kb,\
mem_buffers_kb,mem_cached_kb,mem_used_pct,\
swap_total_kb,swap_used_kb,\
temp_celsius,volt_alarm,cpu_power_est_mw,\
load_1m,load_5m,load_15m,\
disk_free_kb,\
energy_est_delta_wh,energy_est_cumul_wh,energy_est_avg_wh,\
gap_flag"

# Process: 22 columns
PROC_HDR="timestamp,gateway_id,\
pid,state,cpu_pct,\
mem_rss_kb,mem_vsz_kb,mem_swap_kb,mem_used_pct,threads,\
io_read_total_bytes,io_write_total_bytes,\
io_read_delta_bytes,io_write_delta_bytes,\
ctxt_vol_total,ctxt_vol_delta,\
ctxt_nonvol_total,ctxt_nonvol_delta,\
page_fault_min_total,page_fault_min_delta,\
page_fault_maj_total,page_fault_maj_delta"

# ── Helpers ──────────────────────────────────────────────────
log() {
    echo "$(date '+%Y-%m-%dT%H:%M:%S') [pyemon] $*" | tee -a "$LOG_FILE" >&2
}

compute_energy() {
    # args: power_mw  interval_sec  cumul_wh  sample_n
    awk -v p="$1" -v t="$2" -v c="$3" -v n="$4" 'BEGIN {
        delta = (p / 1000) * (t / 3600)
        cumul = c + delta
        avg   = (n > 0) ? cumul / (n + 1) : delta
        printf "%.4f %.4f %.4f\n", delta, cumul, avg
    }'
}

read_disk_free() {
    df "$LOG_DIR" 2>/dev/null | awk 'NR==2{print $4+0}' || echo 0
}

calc_pct() {
    # args: cur_total cur_idle prev_total prev_idle
    awk -v ct="$1" -v ci="$2" -v pt="$3" -v pi="$4" 'BEGIN{
        dt=ct-pt; di=ci-pi
        printf "%.2f", (dt>0) ? (dt-di)/dt*100 : 0
    }'
}

purge_old_logs() {
    find "$LOG_DIR" -maxdepth 1 -name '*.csv' -mtime +"$KEEP_DAYS" -delete 2>/dev/null
    log "Old log purge complete (keep_days=$KEEP_DAYS)"
}

# ── Initialise ───────────────────────────────────────────────
mkdir -p "$LOG_DIR"
echo $$ > /run/telemetry/monitor.pid 2>/dev/null || true

# Session-scoped energy state (resets on each service start)
ENERGY_CUMUL_WH="0"
ENERGY_N=0

# Previous-sample snapshots for delta columns
PREV_CPU_TOTAL=0;  PREV_CPU_IDLE=0
PREV_CPU0_TOTAL=0; PREV_CPU0_IDLE=0
PREV_CPU1_TOTAL=0; PREV_CPU1_IDLE=0
PREV_CPU2_TOTAL=0; PREV_CPU2_IDLE=0
PREV_CPU3_TOTAL=0; PREV_CPU3_IDLE=0
PREV_PROC_JIFFIES=0
PREV_IO_R=0; PREV_IO_W=0
PREV_CTXT_VOL=0; PREV_CTXT_NONVOL=0
PREV_MINFLT=0;   PREV_MAJFLT=0
PREV_PID=""
PREV_EPOCH=0

log "Starting — INTERVAL=${INTERVAL}s  LOG_DIR=${LOG_DIR}  MATCH=${PROCESS_MATCH}"

# ── Main loop ────────────────────────────────────────────────
LOOP_COUNT=0

while true; do
    LOOP_COUNT=$((LOOP_COUNT + 1))

    # Midnight maintenance: purge files older than KEEP_DAYS
    [ $((LOOP_COUNT % 2880)) -eq 0 ] && purge_old_logs

    TS=$(date '+%Y-%m-%dT%H:%M:%S')
    NOW_EPOCH=$(date '+%s')

    # ── Gap flag ─────────────────────────────────────────────
    # First sample after a gap > 2×INTERVAL: jiffie delta covers the
    # gap window, making CPU% artificially inflated — flag it.
    GAP_FLAG=0
    if [ "$PREV_EPOCH" -gt 0 ]; then
        GAP_SECS=$(( NOW_EPOCH - PREV_EPOCH ))
        if [ "$GAP_SECS" -gt $(( INTERVAL * 2 )) ]; then
            GAP_FLAG=1
            log "Sampling gap: ${GAP_SECS}s — CPU figures this sample unreliable (gap_flag=1)"
        fi
    fi
    PREV_EPOCH=$NOW_EPOCH

    TODAY=$(date '+%Y%m%d')

    SYS_FILE="$LOG_DIR/system_${TODAY}.csv"
    PROC_FILE="$LOG_DIR/process_${TODAY}.csv"

    # Create with header if new
    [ ! -f "$SYS_FILE" ]  && { echo "$SYS_HDR"  > "$SYS_FILE";  log "Created $SYS_FILE"; }
    [ ! -f "$PROC_FILE" ] && { echo "$PROC_HDR" > "$PROC_FILE"; log "Created $PROC_FILE"; }

    # Rotate system log if MAX_LINES reached
    SYS_LINES=$(wc -l < "$SYS_FILE" 2>/dev/null || echo 0)
    if [ "$SYS_LINES" -ge "$MAX_LINES" ]; then
        mv "$SYS_FILE" "${SYS_FILE%.csv}_$(date '+%H%M%S').csv"
        echo "$SYS_HDR" > "$SYS_FILE"
        log "Rotated system log: $SYS_FILE"
    fi

    # Rotate process log if MAX_LINES reached
    PROC_LINES=$(wc -l < "$PROC_FILE" 2>/dev/null || echo 0)
    if [ "$PROC_LINES" -ge "$MAX_LINES" ]; then
        mv "$PROC_FILE" "${PROC_FILE%.csv}_$(date '+%H%M%S').csv"
        echo "$PROC_HDR" > "$PROC_FILE"
        log "Rotated process log: $PROC_FILE"
    fi

    # ── CPU (all cores + per-core) ───────────────────────────
    # Field layout in /proc/stat: label user nice system idle iowait irq softirq ...
    read CPU_TOTAL  CPU_IDLE  < <(awk '/^cpu  /{t=0;for(i=2;i<=NF;i++)t+=$i;print t,$5}' /proc/stat)
    read CPU0_TOTAL CPU0_IDLE < <(awk '/^cpu0 /{t=0;for(i=2;i<=NF;i++)t+=$i;print t,$5}' /proc/stat)
    read CPU1_TOTAL CPU1_IDLE < <(awk '/^cpu1 /{t=0;for(i=2;i<=NF;i++)t+=$i;print t,$5}' /proc/stat)
    read CPU2_TOTAL CPU2_IDLE < <(awk '/^cpu2 /{t=0;for(i=2;i<=NF;i++)t+=$i;print t,$5}' /proc/stat)
    read CPU3_TOTAL CPU3_IDLE < <(awk '/^cpu3 /{t=0;for(i=2;i<=NF;i++)t+=$i;print t,$5}' /proc/stat)

    CPU_ALL=$(calc_pct "$CPU_TOTAL"  "$CPU_IDLE"  "$PREV_CPU_TOTAL"  "$PREV_CPU_IDLE")
    CPU0=$(   calc_pct "$CPU0_TOTAL" "$CPU0_IDLE" "$PREV_CPU0_TOTAL" "$PREV_CPU0_IDLE")
    CPU1=$(   calc_pct "$CPU1_TOTAL" "$CPU1_IDLE" "$PREV_CPU1_TOTAL" "$PREV_CPU1_IDLE")
    CPU2=$(   calc_pct "$CPU2_TOTAL" "$CPU2_IDLE" "$PREV_CPU2_TOTAL" "$PREV_CPU2_IDLE")
    CPU3=$(   calc_pct "$CPU3_TOTAL" "$CPU3_IDLE" "$PREV_CPU3_TOTAL" "$PREV_CPU3_IDLE")

    PREV_CPU_TOTAL=$CPU_TOTAL;   PREV_CPU_IDLE=$CPU_IDLE
    PREV_CPU0_TOTAL=$CPU0_TOTAL; PREV_CPU0_IDLE=$CPU0_IDLE
    PREV_CPU1_TOTAL=$CPU1_TOTAL; PREV_CPU1_IDLE=$CPU1_IDLE
    PREV_CPU2_TOTAL=$CPU2_TOTAL; PREV_CPU2_IDLE=$CPU2_IDLE
    PREV_CPU3_TOTAL=$CPU3_TOTAL; PREV_CPU3_IDLE=$CPU3_IDLE

    # ── Memory ───────────────────────────────────────────────
    read MEM_TOTAL MEM_FREE MEM_AVAIL MEM_BUFS MEM_CACHED \
         SWAP_TOTAL SWAP_USED < <(awk '
        /^MemTotal:/{t=$2}    /^MemFree:/{f=$2}
        /^MemAvailable:/{a=$2} /^Buffers:/{b=$2}
        /^Cached:/{c=$2}
        /^SwapTotal:/{st=$2}  /^SwapFree:/{sf=$2}
        END{print t,f,a,b,c,st,st-sf}
    ' /proc/meminfo)
    MEM_USED=$((MEM_TOTAL - MEM_FREE - MEM_BUFS - MEM_CACHED))
    MEM_PCT=$(awk "BEGIN{printf \"%.1f\", $MEM_USED/$MEM_TOTAL*100}")

    # ── Temperature & voltage ─────────────────────────────────
    TEMP_RAW=$(cat /sys/class/hwmon/hwmon0/temp1_input 2>/dev/null || echo 0)
    TEMP=$(awk "BEGIN{printf \"%.1f\", $TEMP_RAW/1000}")
    VOLT_ALARM=$(cat /sys/class/hwmon/hwmon1/in0_lcrit_alarm 2>/dev/null || echo 0)

    # ── Power model & energy ─────────────────────────────────
    # P(mW) = 2000 + (cpu_all_pct / 100) × 3000
    POWER_EST=$(awk "BEGIN{printf \"%d\", 2000 + ($CPU_ALL/100)*3000}")
    read ENERGY_DELTA_WH ENERGY_CUMUL_WH ENERGY_AVG_WH <<< \
        "$(compute_energy "$POWER_EST" "$INTERVAL" "$ENERGY_CUMUL_WH" "$ENERGY_N")"
    ENERGY_N=$((ENERGY_N + 1))

    # ── Load average & disk ───────────────────────────────────
    read LOAD1 LOAD5 LOAD15 < <(awk '{print $1,$2,$3}' /proc/loadavg)
    DISK_FREE=$(read_disk_free)

    # ── Write system row (27 columns, atomic) ────────────────
    # Build the row into a variable; echo writes it in one write()
    # syscall, preventing NUL-byte corruption if killed mid-write.
    SYS_LINE=$(printf \
        "%s,%s,%s,%s,%s,%s,%s,%d,%d,%d,%d,%d,%d,%s,%d,%d,%s,%s,%d,%s,%s,%s,%d,%s,%s,%s,%d" \
        "$TS" "$GATEWAY_ID" \
        "$CPU_ALL" "$CPU0" "$CPU1" "$CPU2" "$CPU3" \
        "$MEM_TOTAL" "$MEM_USED" "$MEM_FREE" "$MEM_AVAIL" \
        "$MEM_BUFS" "$MEM_CACHED" "$MEM_PCT" \
        "$SWAP_TOTAL" "$SWAP_USED" \
        "$TEMP" "$VOLT_ALARM" "$POWER_EST" \
        "$LOAD1" "$LOAD5" "$LOAD15" \
        "$DISK_FREE" \
        "$ENERGY_DELTA_WH" "$ENERGY_CUMUL_WH" "$ENERGY_AVG_WH" \
        "$GAP_FLAG")
    echo "$SYS_LINE" >> "$SYS_FILE"

    # ── Process tracking ─────────────────────────────────────
    TARGET_PID=$(pgrep -f "$PROCESS_MATCH" | head -1)

    if [ -n "$TARGET_PID" ] && [ -d "/proc/$TARGET_PID" ]; then

        # Reset delta counters if PID changed since last sample
        if [ "$TARGET_PID" != "$PREV_PID" ]; then
            PREV_PROC_JIFFIES=0
            PREV_IO_R=0; PREV_IO_W=0
            PREV_CTXT_VOL=0; PREV_CTXT_NONVOL=0
            PREV_MINFLT=0;   PREV_MAJFLT=0
            PREV_PID="$TARGET_PID"
            log "Tracking new PID: $TARGET_PID"
        fi

        # CPU, minflt, majflt from /proc/[pid]/stat
        # Fields: 3=state 10=minflt 12=majflt 14=utime 15=stime
        read PROC_STATE CUR_MINFLT CUR_MAJFLT CUR_UTIME CUR_STIME < <(
            awk '{print $3,$10,$12,$14,$15}' /proc/$TARGET_PID/stat 2>/dev/null \
            || echo "? 0 0 0 0")
        CUR_PROC_JIFFIES=$((CUR_UTIME + CUR_STIME))
        PROC_CPU=$(awk -v cj="$CUR_PROC_JIFFIES" -v pj="$PREV_PROC_JIFFIES" \
                       -v iv="$INTERVAL" -v hz="$HZ" \
            'BEGIN{dj=cj-pj; printf "%.2f", (dj>0&&iv>0)?(dj/hz)/iv*100:0}')
        PREV_PROC_JIFFIES=$CUR_PROC_JIFFIES

        # Memory, threads, and context switches from /proc/[pid]/status
        read PROC_RSS PROC_VSZ PROC_SWAP PROC_THREADS \
             CUR_CTXT_VOL CUR_CTXT_NONVOL < <(awk '
            /^VmRSS:/{rss=$2}  /^VmSize:/{vsz=$2}
            /^VmSwap:/{swap=$2} /^Threads:/{thr=$2}
            /^voluntary_ctxt_switches:/{vol=$2}
            /^nonvoluntary_ctxt_switches:/{nonvol=$2}
            END{printf "%d %d %d %d %d %d\n", rss+0,vsz+0,swap+0,thr+0,vol+0,nonvol+0}
        ' /proc/$TARGET_PID/status 2>/dev/null || echo "0 0 0 0 0 0")
        PROC_MPCT=$(awk "BEGIN{printf \"%.2f\", \
            ($PROC_RSS>0&&$MEM_TOTAL>0)?$PROC_RSS/$MEM_TOTAL*100:0}")

        # I/O from /proc/[pid]/io
        if [ -f "/proc/$TARGET_PID/io" ]; then
            read IO_R_TOT IO_W_TOT < <(
                awk '/^read_bytes:/{r=$2}/^write_bytes:/{w=$2}END{printf "%d %d\n", r+0,w+0}' \
                    /proc/$TARGET_PID/io 2>/dev/null || echo "0 0")
        else
            IO_R_TOT=$PREV_IO_R; IO_W_TOT=$PREV_IO_W
        fi
        IO_R_DELTA=$(( IO_R_TOT - PREV_IO_R ))
        IO_W_DELTA=$(( IO_W_TOT - PREV_IO_W ))
        [ "$IO_R_DELTA" -lt 0 ] && IO_R_DELTA=0
        [ "$IO_W_DELTA" -lt 0 ] && IO_W_DELTA=0
        PREV_IO_R=$IO_R_TOT; PREV_IO_W=$IO_W_TOT

        # Context switch deltas
        CTXT_VOL_DELTA=$(( CUR_CTXT_VOL - PREV_CTXT_VOL ))
        CTXT_NONVOL_DELTA=$(( CUR_CTXT_NONVOL - PREV_CTXT_NONVOL ))
        [ "$CTXT_VOL_DELTA"    -lt 0 ] && CTXT_VOL_DELTA=0
        [ "$CTXT_NONVOL_DELTA" -lt 0 ] && CTXT_NONVOL_DELTA=0
        PREV_CTXT_VOL=$CUR_CTXT_VOL; PREV_CTXT_NONVOL=$CUR_CTXT_NONVOL

        # Page fault deltas
        MINFLT_DELTA=$(( CUR_MINFLT - PREV_MINFLT ))
        MAJFLT_DELTA=$(( CUR_MAJFLT - PREV_MAJFLT ))
        [ "$MINFLT_DELTA" -lt 0 ] && MINFLT_DELTA=0
        [ "$MAJFLT_DELTA" -lt 0 ] && MAJFLT_DELTA=0
        PREV_MINFLT=$CUR_MINFLT; PREV_MAJFLT=$CUR_MAJFLT

        # Write process row (22 columns, atomic)
        PROC_LINE=$(printf \
            "%s,%s,%d,%s,%s,%d,%d,%d,%s,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d" \
            "$TS" "$GATEWAY_ID" \
            "$TARGET_PID" "$PROC_STATE" "$PROC_CPU" \
            "$PROC_RSS" "$PROC_VSZ" "$PROC_SWAP" "$PROC_MPCT" "$PROC_THREADS" \
            "$IO_R_TOT" "$IO_W_TOT" "$IO_R_DELTA" "$IO_W_DELTA" \
            "$CUR_CTXT_VOL"    "$CTXT_VOL_DELTA" \
            "$CUR_CTXT_NONVOL" "$CTXT_NONVOL_DELTA" \
            "$CUR_MINFLT" "$MINFLT_DELTA" \
            "$CUR_MAJFLT" "$MAJFLT_DELTA")
        echo "$PROC_LINE" >> "$PROC_FILE"

    else
        log "Process not found: $PROCESS_MATCH"
        PREV_PID=""
        PREV_PROC_JIFFIES=0
        PREV_IO_R=0; PREV_IO_W=0
        PREV_CTXT_VOL=0; PREV_CTXT_NONVOL=0
        PREV_MINFLT=0;   PREV_MAJFLT=0
    fi

    sleep "$INTERVAL"
done
