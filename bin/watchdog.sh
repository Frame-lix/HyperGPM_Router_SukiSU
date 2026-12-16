#!/system/bin/sh
MODDIR=${0%/*}/..
. "$MODDIR/common.sh"
# Compatibility fallback: 120 seconds for boot readiness, then a 90-second
# routing window. The outer ceiling also bounds a stuck getprop or sleep.
watchdog_cycle() {
  local tries=0
  while [ "$(getprop_safe sys.boot_completed)" != 1 ]; do
    if [ "$tries" -ge 60 ]; then
      log_event watchdog lifecycle all 60 1 timeout boot_not_completed_120s
      return 0
    fi
    sleep 2
    tries=$((tries + 1))
  done
  run_with_timeout 90 boot_cycle service-fallback >/dev/null 2>&1 || return 1
}
run_with_timeout 210 watchdog_cycle >/dev/null 2>&1 || true
