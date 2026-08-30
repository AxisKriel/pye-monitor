#!/bin/sh
# ============================================================
# EG410 Telemetry Discovery Script
# Safe: read-only, no installs, no destructive commands
# Run as root for full sensor access
# ============================================================

SEP="================================================================"
sec() { printf "\n%s\n## %s\n%s\n" "$SEP" "$1" "$SEP"; }

sec "SYSTEM IDENTITY"
uname -a
cat /etc/os-release 2>/dev/null || cat /etc/openwrt_release 2>/dev/null || echo "(no os-release)"
cat /proc/cpuinfo | grep -E "model name|Hardware|Revision|Serial" | head -20
echo "Uptime: $(cat /proc/uptime)"

sec "AVAILABLE MONITORING TOOLS"
for cmd in top htop vmstat iostat mpstat sar pidstat ps free df \
           sensors i2cdetect i2cdump i2cget iw ubus \
           collectd telegraf node_exporter \
           cat awk sed grep egrep; do
    which $cmd 2>/dev/null && echo "  FOUND: $cmd" || echo "  missing: $cmd"
done

sec "PROC - CPU STAT (snapshot)"
cat /proc/stat | head -20

sec "PROC - MEMINFO"
cat /proc/meminfo

sec "PROC - CPUINFO"
cat /proc/cpuinfo

sec "PROC - LOADAVG"
cat /proc/loadavg

sec "PROC - DISK/IO (diskstats)"
cat /proc/diskstats

sec "PROC - NET STATS"
cat /proc/net/dev

sec "HWMON - HARDWARE SENSOR DEVICES"
if [ -d /sys/class/hwmon ]; then
    for hwmon in /sys/class/hwmon/hwmon*; do
        name=$(cat "$hwmon/name" 2>/dev/null || echo "unknown")
        echo "\n--- $hwmon ($name) ---"
        ls "$hwmon/" 2>/dev/null
        # dump all readable attribute values
        for f in "$hwmon"/*_input "$hwmon"/*_label "$hwmon"/*_max \
                 "$hwmon"/*_crit "$hwmon"/power*; do
            [ -f "$f" ] && printf "  %-40s = %s\n" "$f" "$(cat $f 2>/dev/null)"
        done
    done
else
    echo "No /sys/class/hwmon found"
fi

sec "THERMAL ZONES"
if [ -d /sys/class/thermal ]; then
    for zone in /sys/class/thermal/thermal_zone*; do
        type=$(cat "$zone/type" 2>/dev/null)
        temp=$(cat "$zone/temp" 2>/dev/null)
        echo "  $zone  type=$type  temp=$temp (millidegC)"
    done
else
    echo "No thermal zones found"
fi

sec "POWER SUPPLY / BATTERY"
if [ -d /sys/class/power_supply ]; then
    for ps in /sys/class/power_supply/*; do
        echo "\n--- $ps ---"
        for f in "$ps"/*; do
            [ -f "$f" ] && printf "  %-30s = %s\n" "$(basename $f)" "$(cat $f 2>/dev/null)"
        done
    done
else
    echo "No /sys/class/power_supply found"
fi

sec "I2C BUSES"
if [ -d /sys/bus/i2c ]; then
    ls /dev/i2c-* 2>/dev/null || echo "No /dev/i2c-* devices"
    ls /sys/bus/i2c/devices/ 2>/dev/null
    echo "\nI2C device names:"
    for d in /sys/bus/i2c/devices/*/name; do
        [ -f "$d" ] && echo "  $d = $(cat $d)"
    done
else
    echo "No I2C bus found"
fi

sec "I2C SCAN (buses 0-5, if i2cdetect available)"
if which i2cdetect >/dev/null 2>&1; then
    for bus in 0 1 2 3 4 5; do
        [ -e "/dev/i2c-$bus" ] && {
            echo "\n--- Bus $bus ---"
            i2cdetect -y -r $bus 2>/dev/null
        }
    done
else
    echo "i2cdetect not available"
fi

sec "INA / POWER MONITOR CHIP DETECTION"
echo "Searching sysfs for known power monitor chips..."
find /sys -name "*.name" 2>/dev/null | xargs grep -li "ina\|ina219\|ina226\|ina3221\|pac\|ltc\|ads" 2>/dev/null
echo "\nSearching /sys/bus/i2c for power-related drivers:"
ls /sys/bus/i2c/drivers/ 2>/dev/null | grep -iE "ina|pac|ltc|ads|power|pmbus"

sec "SYSFS POWER DOMAINS"
find /sys/devices -name "power" -type d 2>/dev/null | head -20
echo "\nRuntime PM entries:"
find /sys/devices -name "runtime_status" 2>/dev/null | head -20 | while read f; do
    printf "  %-60s = %s\n" "$f" "$(cat $f 2>/dev/null)"
done

sec "CGROUPS (for per-process resource limiting/tracking)"
mount | grep cgroup
ls /sys/fs/cgroup/ 2>/dev/null
cat /proc/cgroups 2>/dev/null

sec "RUNNING PROCESSES (full list)"
ps aux 2>/dev/null || ps 2>/dev/null

sec "TOP PROCESSES BY CPU (snapshot)"
top -bn1 2>/dev/null | head -30

sec "PROC PID LAYOUT (example: pid 1)"
echo "Files in /proc/1/:"
ls /proc/1/ 2>/dev/null
echo "\n/proc/1/status:"
cat /proc/1/status 2>/dev/null
echo "\n/proc/1/stat:"
cat /proc/1/stat 2>/dev/null
echo "\n/proc/1/smaps_rollup (memory):"
cat /proc/1/smaps_rollup 2>/dev/null || echo "smaps_rollup not available"
echo "\n/proc/1/io (disk io per process):"
cat /proc/1/io 2>/dev/null || echo "io accounting not available"

sec "KERNEL MODULES LOADED"
lsmod 2>/dev/null || cat /proc/modules 2>/dev/null

sec "OPENWRT UBUS / UCI (if present)"
which ubus >/dev/null 2>&1 && ubus list 2>/dev/null | head -30 || echo "ubus not found"
which uci  >/dev/null 2>&1 && echo "uci available" || echo "uci not found"

sec "NETWORK INTERFACES"
ip addr 2>/dev/null || ifconfig 2>/dev/null

sec "MOUNTS & FILESYSTEMS"
mount
df -h 2>/dev/null

sec "DISCOVERY COMPLETE"
echo "Paste ALL of the above output back to Claude for analysis."
