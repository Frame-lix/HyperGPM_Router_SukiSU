#!/system/bin/sh
MODDIR=${0%/*}
. "$MODDIR/common.sh"
run_with_timeout 90 boot_cycle boot-completed >/dev/null 2>&1 \
  || log_event boot_cycle lifecycle all 1 "$?" failed boot_completed
