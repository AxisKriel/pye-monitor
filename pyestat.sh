#!/bin/bash
# =============================================================
# EG410 Quick Status — prints current telemetry values live
# Run at any time; does NOT interfere with the monitor daemon
# =============================================================

PROCESS_MATCH=${1:-"firmware/app/run.py"}

ts()   { date '+%Y-%m-%dT%H:%M:%S'; }
bar()  { printf '%0.s─' $(seq 1 60); echo; }

bar
echo "  EG410 Live Status — $(ts)"
bar

# CPU (two-sample, 1s apart for accuracy)
echo "  Sampling CPU for 1s..."
cpu1=$(awk '/^cpu /{print $2+$3+$4+$5+$6+$7+$8+$9}' /proc/stat); \
idle1=$(awk '/^cpu /{print $5}' /proc/stat); sleep 1; \
cpu2=$(awk '/^cpu /{print $2+$3+$4+$5+$6+$7+$8+$9}' /proc/stat); \
idle2=$(awk '/^cpu /{print $5}' /proc/stat)
CPU_PCT=$(awk "BEGIN{dt=$cpu2-$cpu1; di=$idle2-$idle1; printf \"%.1f\", (dt>0)?(dt-di)/dt*100:0}")

# Memory
read MEM_TOTAL MEM_USED MEM_FREE MEM_AVAIL < <(awk '
  /^MemTotal:/{t=$2} /^MemFree:/{f=$2} /^MemAvailable:/{a=$2}
  END{print t, t-f-0, f, a}' /proc/meminfo)
MEM_PCT=$(awk "BEGIN{printf \"%.1f\", $MEM_USED/$MEM_TOTAL*100}")

# Temperature
TEMP=$(awk 'BEGIN{printf "%.1f", '$(cat /sys/class/hwmon/hwmon0/temp1_input 2>/dev/null || echo 0)'/1000}')

# Voltage alarm
VOLT=$(cat /sys/class/hwmon/hwmon1/in0_lcrit_alarm 2>/dev/null || echo "N/A")
VOLT_STR="OK"
[ "$VOLT" = "1" ] && VOLT_STR="⚠ UNDER-VOLTAGE"

# Power estimate
POWER=$(awk "BEGIN{printf \"%d\", 2000 + ($CPU_PCT/100)*3000}")

# Load
read L1 L5 L15 < <(awk '{print $1,$2,$3}' /proc/loadavg)

printf "\n  %-20s %s%%\n"    "CPU (all cores):"  "$CPU_PCT"
printf "  %-20s %s / %s kB  (%s%%)\n" "Memory:" "$MEM_USED" "$MEM_TOTAL" "$MEM_PCT"
printf "  %-20s %s°C\n"      "Temperature:"      "$TEMP"
printf "  %-20s %s mW (model estimate)\n" "Power:" "$POWER"
printf "  %-20s %s\n"        "Voltage:"          "$VOLT_STR"
printf "  %-20s %s %s %s\n"  "Load avg:"         "$L1" "$L5" "$L15"

# Disk
DISK=$(df /var/log 2>/dev/null | awk 'NR==2{printf "%s used of %s (%s)", $3, $2, $5}')
printf "  %-20s %s\n"  "Disk (/var/log):" "$DISK"

# Process
PID=$(pgrep -f "$PROCESS_MATCH" | tail -1)
echo ""
bar
if [ -n "$PID" ] && [ -d "/proc/$PID" ]; then
    echo "  Process: $PROCESS_MATCH (PID $PID)"
    bar
    STATE=$(awk '{print $3}' /proc/$PID/stat)
    THREADS=$(awk '/^Threads:/{print $2}' /proc/$PID/status)
    RSS=$(awk '/^VmRSS:/{print $2}' /proc/$PID/status)
    VSZ=$(awk '/^VmSize:/{print $2}' /proc/$PID/status)
    SWAP=$(awk '/^VmSwap:/{print $2}' /proc/$PID/status)
    MPCT=$(awk "BEGIN{printf \"%.1f\", $RSS/$MEM_TOTAL*100}")

    # Process CPU (1-second sample)
    j1=$(awk '{print $14+$15}' /proc/$PID/stat); sleep 1; j2=$(awk '{print $14+$15}' /proc/$PID/stat 2>/dev/null || echo $j1)
    PCPU=$(awk "BEGIN{printf \"%.1f\", ($j2-$j1)/100*100}")

    # I/O
    if [ -f /proc/$PID/io ]; then
        IO_R=$(awk '/^read_bytes:/{print $2}' /proc/$PID/io)
        IO_W=$(awk '/^write_bytes:/{print $2}' /proc/$PID/io)
        printf "  %-20s %s%%  (threads: %s, state: %s)\n" "Process CPU:" "$PCPU" "$THREADS" "$STATE"
        printf "  %-20s %s kB RSS / %s kB VSZ (%s%%)\n" "Process Memory:" "$RSS" "$VSZ" "$MPCT"
        printf "  %-20s %s kB\n" "Process Swap:" "$SWAP"
        printf "  %-20s read=%s bytes  write=%s bytes (lifetime)\n" "Process I/O:" "$IO_R" "$IO_W"
    else
        printf "  %-20s %s%%\n" "Process CPU:" "$PCPU"
        printf "  %-20s %s kB RSS (%s%%)\n" "Process Memory:" "$RSS" "$MPCT"
    fi
else
    echo "  Process '$PROCESS_MATCH' — NOT FOUND"
fi
bar
echo "  CSV logs: /var/log/telemetry/"
echo "  Monitor PID: $(cat /run/telemetry/monitor.pid 2>/dev/null || echo 'not running')"
bar
