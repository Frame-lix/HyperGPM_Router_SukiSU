#!/system/bin/sh
ui_print "- HyperOS Google Passkey Router 1.1.0"
ui_print "- Script-only SukiSU/KernelSU module"
ui_print "- Checks each unlocked profile and preserves existing backups"
ui_print "- Reboot after installation, then press module Action once"
for script in action.sh service.sh boot-completed.sh post-fs-data.sh uninstall.sh bin/hypergpmctl.sh bin/watchdog.sh; do
  chmod 0755 "$MODPATH/$script" || abort "! Cannot prepare $script"
done
umask 077
mkdir -p /data/adb/hypergpm-router/logs 2>/dev/null || true
chmod 0700 /data/adb/hypergpm-router /data/adb/hypergpm-router/logs 2>/dev/null || true
