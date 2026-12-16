#!/system/bin/sh
# KernelSU/SukiSU has a dedicated boot-completed entry point. Do not load
# the router or touch the data directory until Android services are ready.
if [ "${KSU:-}" = true ] || [ "${KSU_LATE_LOAD:-0}" = 1 ]; then exit 0; fi
sh "${0%/*}/bin/watchdog.sh" >/dev/null 2>&1 &
