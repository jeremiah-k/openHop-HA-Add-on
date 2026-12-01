#!/bin/sh
set -eu
umask 077

log() {
    printf '%s\n' "[openhop-repeater-ha] $*"
}

fatal() {
    printf '%s\n' "[openhop-repeater-ha] ERROR: $*" >&2
    exit 1
}

CONFIG_DIR="${OPENHOP_ADDON_CONFIG_DIR:-/config}"
CONFIG_FILE="${CONFIG_DIR}/config.yaml"
DATA_DIR="${OPENHOP_ADDON_DATA_DIR:-/var/lib/openhop_repeater}"
RUNTIME_CONFIG_DIR="${OPENHOP_ADDON_RUNTIME_CONFIG_DIR:-/etc/openhop_repeater}"
TEMPLATE_CONFIG_FILE="${OPENHOP_ADDON_TEMPLATE_CONFIG:-/usr/share/openhop-repeater/config.yaml.example}"
CONFIG_HELPER="${OPENHOP_ADDON_CONFIG_HELPER:-/usr/local/lib/openhop-addon/config_bootstrap.py}"
PYTHON="${OPENHOP_ADDON_PYTHON:-$(command -v python3)}"
STABLE_SECONDS="${OPENHOP_ADDON_STABLE_SECONDS:-30}"
MAX_RAPID_RESTARTS="${OPENHOP_ADDON_MAX_RAPID_RESTARTS:-3}"
RESTART_DELAY="${OPENHOP_ADDON_RESTART_DELAY:-1}"

for integer_value in "${STABLE_SECONDS}" "${MAX_RAPID_RESTARTS}"; do
    case "${integer_value}" in
        ''|*[!0-9]*) fatal "lifecycle limits must be non-negative integers" ;;
    esac
done

if [ -z "${PYTHON}" ] || [ ! -x "${PYTHON}" ]; then
    fatal "python3 is unavailable"
fi

[ -r "${TEMPLATE_CONFIG_FILE}" ] || fatal "packaged configuration template is missing"
[ -r "${CONFIG_HELPER}" ] || fatal "configuration bootstrap helper is missing"

# Some upstream images install Python packages into a non-root user's local
# site-packages directory. Make those dependencies visible before invoking the
# bootstrap helper as well as the repeater runtime.
for site_dir in /home/*/.local/lib/python*/site-packages; do
    if [ -d "${site_dir}" ]; then
        PYTHONPATH="${site_dir}${PYTHONPATH:+:${PYTHONPATH}}"
    fi
done
export PYTHONPATH

mkdir -p "${CONFIG_DIR}" "${DATA_DIR}"

# The Home Assistant Supervisor stores the add-on options in the add-on data
# volume at /data, independently of the repeater storage directory.
# The override also supports standalone wrapper tests.
OPTIONS_FILE="${OPENHOP_ADDON_OPTIONS_FILE:-/data/options.json}"
# Reserve five seconds for teardown outside the repeater. Clamp before
# returning to the shell, where arithmetic has a platform-dependent range.
STOP_TIMEOUT="$("${PYTHON}" -I -c '
import json
import sys

path, override = sys.argv[1:]
if override:
    if not override.isascii() or not override.isdecimal():
        sys.exit("stop timeout must be a positive integer")
    digits = override.lstrip("0")
    value = 295 if len(digits) > 3 else int(digits or "0")
else:
    try:
        with open(path, encoding="utf-8") as handle:
            options = json.load(handle)
    except FileNotFoundError:
        options = {}
    except (OSError, ValueError):
        sys.exit("cannot read add-on options")
    if not isinstance(options, dict):
        sys.exit("add-on options must be an object")
    value = options.get("stop_timeout", 8)

if type(value) is not int or value < 1:
    sys.exit("stop timeout must be a positive integer")
print(min(value, 295))
' "${OPTIONS_FILE}" "${OPENHOP_ADDON_STOP_TIMEOUT:-}")" || fatal "invalid stop timeout"

# The repeater runtime compares the stop deadline the deployment grants it
# against the budget its managed plugin shutdown needs. Declare the deadline
# this add-on actually grants, so the runtime can detect an insufficient
# budget and report it instead of truncating a plugin drain unnoticed.
export OPENHOP_STOP_TIMEOUT_SECONDS="${STOP_TIMEOUT}"
unset OPENHOP_MANAGER_STOP_TIMEOUT_SECONDS
log "stop deadline granted to the repeater runtime: ${STOP_TIMEOUT}s"

"${PYTHON}" "${CONFIG_HELPER}" bootstrap "${TEMPLATE_CONFIG_FILE}" "${CONFIG_FILE}"

if [ "$(readlink "${RUNTIME_CONFIG_DIR}" 2>/dev/null || true)" != "${CONFIG_DIR}" ]; then
    rm -rf "${RUNTIME_CONFIG_DIR}"
    mkdir -p "$(dirname "${RUNTIME_CONFIG_DIR}")"
    ln -s "${CONFIG_DIR}" "${RUNTIME_CONFIG_DIR}"
fi

# Older channel images predate the plugin manager. Only fall back when its
# supervisor module is absent, never when an installed supervisor fails to run.
RUNTIME_MODULE="$("${PYTHON}" -c '
import importlib.util

module = "repeater.plugins.container_supervisor"
try:
    spec = importlib.util.find_spec(module)
except ModuleNotFoundError as exc:
    if exc.name not in {"repeater.plugins", module}:
        raise
    spec = None
print(module if spec is not None else "repeater.main")
')"
log "using runtime ${RUNTIME_MODULE}"

# Keep the child and its deadline under one owner. No separate watchdog can
# signal a PID that has already been reaped and reused.
exec "${PYTHON}" -I -c '
import signal
import subprocess
import sys
import time

module, config, stable, maximum, delay, timeout = sys.argv[1:]
stable, maximum, timeout = int(stable), int(maximum), int(timeout)
delay = float(delay)
if not 0 <= delay < float("inf"):
    sys.exit("invalid restart delay")
stop_at = None

def request_stop(signum, frame):
    global stop_at
    if stop_at is None:
        stop_at = time.monotonic()

def log(message, *, error=False):
    print("[openhop-repeater-ha] " + message,
          file=sys.stderr if error else sys.stdout, flush=True)

signal.signal(signal.SIGTERM, request_stop)
signal.signal(signal.SIGINT, request_stop)
rapid_restarts = 0
while stop_at is None:
    started = time.monotonic()
    child = subprocess.Popen([sys.executable, "-m", module, "--config", config])
    log("repeater process started")
    # Only this thread reaps or signals child. While it remains unreaped,
    # its PID cannot be recycled; Popen also refuses signals after poll.
    while stop_at is None:
        try:
            child.wait(timeout=0.1)
            break
        except subprocess.TimeoutExpired:
            pass
    if stop_at is not None:
        child.terminate()
        try:
            result = child.wait(timeout=max(0, stop_at + timeout - time.monotonic()))
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()
            log("ERROR: repeater exceeded stop deadline; forcing shutdown", error=True)
            sys.exit(1)
        if result:
            log(f"ERROR: repeater stopped with status {result}", error=True)
            sys.exit(1)
        sys.exit(0)
    if child.returncode != 0:
        log(f"ERROR: repeater exited unexpectedly with status {child.returncode}", error=True)
        sys.exit(1)
    if time.monotonic() - started >= stable:
        rapid_restarts = 0
    rapid_restarts += 1
    if rapid_restarts > maximum:
        log(f"ERROR: rapid restart limit exceeded after {rapid_restarts} clean exits", error=True)
        sys.exit(1)
    log("repeater requested a restart; starting the packaged runtime again")
    restart_at = time.monotonic() + delay
    while stop_at is None and time.monotonic() < restart_at:
        time.sleep(min(0.1, max(0, restart_at - time.monotonic())))
' "${RUNTIME_MODULE}" "${RUNTIME_CONFIG_DIR}/config.yaml" \
    "${STABLE_SECONDS}" "${MAX_RAPID_RESTARTS}" "${RESTART_DELAY}" "${STOP_TIMEOUT}"
