#!/bin/bash
# =============================================================
# install_pyemon.sh — non-interactive installer for the pyemon
# telemetry collector (systemd service).
#
# Safe to call from another install script:
#     bash /path/to/pye-monitor/install_pyemon.sh
# Exits non-zero on failure, prompts for nothing.
#
# Environment overrides (all optional):
#   BIN_PATH        install path of the collector   (/usr/local/bin/pyemon)
#   UNIT_PATH       install path of the unit file   (/etc/systemd/system/pyemon.service)
#   SRC_SCRIPT      collector source                (<script dir>/pyemon.sh)
#   SRC_UNIT        unit source                     (<script dir>/pyemon.service)
#   LOG_DIR         telemetry output dir            (/var/log/telemetry)
#   RUN_DIR         pid dir                         (/run/telemetry)
#   INTERVAL        sample period, seconds          (unit default)
#   MAX_LINES       rows per CSV before rotation    (unit default)
#   PROCESS_MATCH   pgrep pattern for the workload  (unit default)
#   KEEP_DAYS       CSV retention                   (unit default)
#   GATEWAY_ID      id written into every row       (unit default: hostname)
#   ENABLE_SERVICE  enable at boot, 1/0             (1)
#   START_SERVICE   start now, 1/0                  (1)
#   LEGACY_SERVICES space-separated old unit names to stop+disable
#                                                   ("pyemon13.service")
#   REMOVE_LEGACY_UNITS  also delete the old unit files, 1/0   (0)
# Any of INTERVAL/MAX_LINES/PROCESS_MATCH/KEEP_DAYS/GATEWAY_ID that is set
# is written to a systemd drop-in, leaving pyemon.service itself untouched.
# =============================================================
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

SRC_SCRIPT="${SRC_SCRIPT:-$SCRIPT_DIR/pyemon.sh}"
SRC_UNIT="${SRC_UNIT:-$SCRIPT_DIR/pyemon.service}"
BIN_PATH="${BIN_PATH:-/usr/local/bin/pyemon}"
UNIT_PATH="${UNIT_PATH:-/etc/systemd/system/pyemon.service}"
LOG_DIR="${LOG_DIR:-/var/log/telemetry}"
RUN_DIR="${RUN_DIR:-/run/telemetry}"
ENABLE_SERVICE="${ENABLE_SERVICE:-1}"
START_SERVICE="${START_SERVICE:-1}"
# Staging devices ran the collector under an older unit name; retire it so the
# two daemons never write the same CSVs at once.
LEGACY_SERVICES="${LEGACY_SERVICES:-pyemon13.service}"
REMOVE_LEGACY_UNITS="${REMOVE_LEGACY_UNITS:-0}"

SERVICE_NAME="$(basename "$UNIT_PATH")"
DROPIN_DIR="${UNIT_PATH}.d"
DROPIN="$DROPIN_DIR/10-install.conf"

# ── Privilege escalation, without prompting ──────────────────
if [ "$(id -u)" -eq 0 ]; then
    SUDO=""
elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    SUDO="sudo -n"
else
    echo "❌ ~ install_pyemon: needs root (or passwordless sudo)" >&2
    exit 1
fi

# ── Preconditions ────────────────────────────────────────────
for f in "$SRC_SCRIPT" "$SRC_UNIT"; do
    [ -f "$f" ] || { echo "❌ ~ install_pyemon: missing source file '$f'" >&2; exit 1; }
done

if ! command -v systemctl >/dev/null 2>&1; then
    echo "❌ ~ install_pyemon: systemd not available on this host" >&2
    exit 1
fi

echo "🚀 ~ Installing 'pyemon' telemetry collector..."

# ── Retire legacy units ──────────────────────────────────────
# Runs before the install so an old collector is never left running
# against the same LOG_DIR as the new one.
for legacy in $LEGACY_SERVICES; do
    case "$legacy" in
        *.service) ;;
        *) legacy="${legacy}.service" ;;
    esac
    if [ "$legacy" = "$SERVICE_NAME" ]; then
        continue
    fi

    # is-active/is-enabled return non-zero for "no"; guard so -e does not trip
    active=0
    if $SUDO systemctl is-active --quiet "$legacy"; then active=1; fi
    enabled=0
    if $SUDO systemctl is-enabled --quiet "$legacy" 2>/dev/null; then enabled=1; fi

    unit_file=""
    for d in /etc/systemd/system /lib/systemd/system /usr/lib/systemd/system; do
        if [ -f "$d/$legacy" ]; then unit_file="$d/$legacy"; break; fi
    done

    if [ "$active" -eq 0 ] && [ "$enabled" -eq 0 ] && [ -z "$unit_file" ]; then
        continue
    fi

    echo "🧹 ~ Retiring legacy unit '$legacy' (active=$active enabled=$enabled)"
    if [ "$active" -eq 1 ]; then
        $SUDO systemctl stop "$legacy" || true
    fi
    if [ "$enabled" -eq 1 ]; then
        $SUDO systemctl disable "$legacy" >/dev/null 2>&1 || true
    fi

    if [ "$REMOVE_LEGACY_UNITS" = "1" ] && [ -n "$unit_file" ]; then
        case "$unit_file" in
            /etc/systemd/system/*)
                $SUDO rm -f "$unit_file"
                $SUDO rm -rf "${unit_file}.d"
                echo "🗑️  ~ Removed '$unit_file'" ;;
            *)
                echo "⚠️  ~ '$unit_file' is vendor-provided, left in place (disabled)" >&2 ;;
        esac
    fi
done

# ── Install collector + unit ─────────────────────────────────
$SUDO mkdir -p "$(dirname "$BIN_PATH")" "$(dirname "$UNIT_PATH")" "$LOG_DIR" "$RUN_DIR"
$SUDO install -m 0755 "$SRC_SCRIPT" "$BIN_PATH"
$SUDO install -m 0644 "$SRC_UNIT" "$UNIT_PATH"
$SUDO chmod 755 "$LOG_DIR"

# ── Optional config drop-in ──────────────────────────────────
DROPIN_BODY=""
for var in INTERVAL MAX_LINES PROCESS_MATCH KEEP_DAYS GATEWAY_ID LOG_DIR; do
    if [ -n "${!var:-}" ]; then
        # LOG_DIR always has a value here; only override when it differs
        if [ "$var" = "LOG_DIR" ] && [ "$LOG_DIR" = "/var/log/telemetry" ]; then
            continue
        fi
        DROPIN_BODY="${DROPIN_BODY}Environment=\"${var}=${!var}\""$'\n'
    fi
done

# A LOG_DIR outside the unit's default must be declared writable, otherwise a
# unit using ProtectSystem=strict cannot write there. Harmless under a unit
# using ProtectSystem=full, where the path is already writable.
# The leading "-" makes systemd skip the path instead of failing the unit if it
# is missing at start (e.g. LOG_DIR on a mount that is not up yet).
if [ "$LOG_DIR" != "/var/log/telemetry" ]; then
    DROPIN_BODY="${DROPIN_BODY}ReadWritePaths=-${LOG_DIR}"$'\n'
fi

if [ -n "$DROPIN_BODY" ]; then
    $SUDO mkdir -p "$DROPIN_DIR"
    printf '[Service]\n%s' "$DROPIN_BODY" | $SUDO tee "$DROPIN" >/dev/null
    echo "⚙️  ~ Wrote config drop-in with: $(echo "$DROPIN_BODY" | tr '\n' ' ')"
else
    $SUDO rm -f "$DROPIN"
fi

# ── Activate ─────────────────────────────────────────────────
$SUDO systemctl daemon-reload

if [ "$ENABLE_SERVICE" = "1" ]; then
    $SUDO systemctl enable "$SERVICE_NAME" >/dev/null
fi

if [ "$START_SERVICE" = "1" ]; then
    # restart, not start — makes re-running the installer pick up new code
    $SUDO systemctl restart "$SERVICE_NAME"
    # give it a moment to fail fast on a bad unit / bad script
    for _ in 1 2 3 4 5; do
        if $SUDO systemctl is-active --quiet "$SERVICE_NAME"; then break; fi
        sleep 1
    done
    if ! $SUDO systemctl is-active --quiet "$SERVICE_NAME"; then
        echo "❌ ~ install_pyemon: '$SERVICE_NAME' failed to start" >&2
        $SUDO systemctl status "$SERVICE_NAME" --no-pager --lines=20 >&2 || true
        exit 1
    fi
fi

echo "✅ ~ Installed '$BIN_PATH' and '$UNIT_PATH'"
echo "📂 ~ Telemetry CSVs will be written to '$LOG_DIR'"
if [ "$START_SERVICE" = "1" ]; then
    echo "🔄 ~ Service '$SERVICE_NAME' is running (enabled=$ENABLE_SERVICE)"
else
    echo "⏸️  ~ Service '$SERVICE_NAME' installed but not started (enabled=$ENABLE_SERVICE)"
fi
