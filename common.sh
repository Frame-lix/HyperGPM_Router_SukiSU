#!/system/bin/sh
# Shared routing and diagnostics helpers for HyperGPM Router.

MODDIR=${MODDIR:-${0%/*}}
DATA_DIR=${HYPERGPM_DATA_DIR:-/data/adb/hypergpm-router}
LOG_DIR=$DATA_DIR/logs
CONF_DIR=$DATA_DIR/conf
BACKUP_DIR=$DATA_DIR/backup
STATE_DIR=$DATA_DIR/state
APPLY_LOCK_DIR=$DATA_DIR/apply.lock
PROFILE_FILE=${HYPERGPM_PROFILE_FILE:-$MODDIR/compat-profiles.conf}
FINGERPRINT_FILE=$STATE_DIR/success.fingerprint
QUICK_CHECK_FILE=$STATE_DIR/quick-check
CONFLICT_FILE=$STATE_DIR/conflicts.summary
MODULES_ROOT=${HYPERGPM_MODULES_ROOT:-/data/adb/modules}
umask 077
mkdir -p "$LOG_DIR" "$CONF_DIR" "$BACKUP_DIR" "$STATE_DIR" 2>/dev/null || true
chmod 0700 "$DATA_DIR" "$LOG_DIR" "$CONF_DIR" "$BACKUP_DIR" "$STATE_DIR" 2>/dev/null || true

GMS_PKG=com.google.android.gms
CHROME_PKG=com.android.chrome

CREDENTIAL_PROVIDER_ACTION=android.service.credentials.CredentialProviderService
SYSTEM_CREDENTIAL_PROVIDER_ACTION=android.service.credentials.system.CredentialProviderService
GMS_PASSKEY_COMPONENT="$GMS_PKG/.auth.api.credentials.credman.service.PasswordAndPasskeyService"
GMS_AUTOFILL_COMPONENT="$GMS_PKG/.autofill.service.AutofillService"
AUTOFILL_SERVICE_ACTION=android.service.autofill.AutofillService
CREDENTIAL_PROVIDER_PERMISSION=android.permission.BIND_CREDENTIAL_PROVIDER_SERVICE
AUTOFILL_SERVICE_PERMISSION=android.permission.BIND_AUTOFILL_SERVICE

MAX_GMS_PROVIDERS=4
MAX_ENABLED_PROVIDERS=12
MAX_PROVIDER_VALUE_BYTES=2048
QUERY_TIMEOUT_SECONDS=4
SETTINGS_TIMEOUT_SECONDS=3
REPORT_TIMEOUT_SECONDS=6
REPORT_TOTAL_SECONDS=30
LOG_MAX_BYTES=131072
CONFLICT_MAX_MODULES=64
CONFLICT_MAX_FILES=128
CONFLICT_MAX_FILES_PER_MODULE=12
CONFLICT_MAX_FILE_BYTES=65536
CONFLICT_TOTAL_SECONDS=4

file_size() {
  stat -c '%s' "$1" 2>/dev/null || stat -f '%z' "$1" 2>/dev/null
}

now() { date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || toybox date '+%Y-%m-%d %H:%M:%S'; }
log_file() { echo "$LOG_DIR/router.log"; }

rotate_router_log() {
  local file size
  file=$(log_file)
  [ -f "$file" ] || return 0
  size=$(file_size "$file")
  case "$size" in ''|*[!0-9]*) return 0 ;; esac
  [ "$size" -le "$LOG_MAX_BYTES" ] && return 0
  [ ! -f "$file.1" ] || mv "$file.1" "$file.2" 2>/dev/null || true
  mv "$file" "$file.1" 2>/dev/null || true
}

log() {
  rotate_router_log
  echo "[$(now)] $*" >> "$(log_file)"
}
println() { echo "$*"; log "$*"; }

secure_state_file() {
  [ -e "$1" ] && chmod 0600 "$1" 2>/dev/null || true
}

sanitize_event_value() {
  printf '%s' "$1" | tr '\r\n\t ' '____' | cut -c 1-200
}

log_event() {
  local event
  event=$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$@" | awk -F '\t' '
    { for (i=1; i<=7; i++) { gsub(/[\r\n ]/, "_", $i); $i=substr($i,1,200) }
      printf "event phase=%s category=%s user=%s attempt=%s rc=%s status=%s detail=%s", $1,$2,$3,$4,$5,$6,$7; exit }')
  log "$event"
}

CR=$(printf '\r')
getprop_safe() {
  local value
  value=$(getprop "$1" 2>/dev/null) || value=''
  printf '%s\n' "${value%"$CR"}"
}

terminate_process_tree() {
  local pid="$1" child children stat line parent
  case "$pid" in ''|*[!0-9]*) return ;; esac
  # Stop parents before enumerating children: a stopped shell cannot launch
  # another settings writer between enumeration and termination.
  kill -STOP "$pid" 2>/dev/null || return 0
  children=''
  if [ -d /proc/self ]; then
    for stat in /proc/[0-9]*/stat; do
      IFS= read -r line < "$stat" 2>/dev/null || continue
      child=${line%% *}; line=${line##*) }; line=${line#* }
      parent=${line%% *}
      [ "$parent" != "$pid" ] || children="$children $child"
    done
  else
    children=$(ps -eo pid=,ppid= 2>/dev/null | awk -v parent="$pid" '$2 == parent {print $1}')
  fi
  for child in $children; do terminate_process_tree "$child"; done
  kill -KILL "$pid" 2>/dev/null || true
}

run_with_timeout() {
  (
    seconds=$1
    shift
    capture_dir=$(mktemp -d "${HYPERGPM_TIMEOUT_DIR:-$DATA_DIR}/command.XXXXXX") || exit 125
    HYPERGPM_TIMEOUT_CHILD='' HYPERGPM_TIMEOUT_WATCHDOG=''
    trap 'trap - EXIT INT TERM; [ -z "$HYPERGPM_TIMEOUT_CHILD" ] || terminate_process_tree "$HYPERGPM_TIMEOUT_CHILD"; [ -z "$HYPERGPM_TIMEOUT_WATCHDOG" ] || terminate_process_tree "$HYPERGPM_TIMEOUT_WATCHDOG"; rm -rf "$capture_dir"' EXIT
    trap 'exit 143' TERM
    trap 'exit 130' INT
    # File-size limits also bound diagnostics produced without newline breaks.
    (
      # Only descendants inherit this directory. The cleanup trap must
      # retain its own path after the wrapped function has returned.
      ulimit -f 1024 2>/dev/null || exit 125
      HYPERGPM_TIMEOUT_DIR="$capture_dir" "$@"
    ) > "$capture_dir/out" 2> "$capture_dir/err" &
    HYPERGPM_TIMEOUT_CHILD=$!
    (
      command sleep "$seconds" &
      sleeper=$!
      trap 'kill "$sleeper" 2>/dev/null; wait "$sleeper" 2>/dev/null; exit 0' TERM INT
      : > "$capture_dir/timer-ready"
      wait "$sleeper" || exit 0
      : > "$capture_dir/expired"
      terminate_process_tree "$HYPERGPM_TIMEOUT_CHILD"
    ) &
    HYPERGPM_TIMEOUT_WATCHDOG=$!
    wait "$HYPERGPM_TIMEOUT_CHILD"
    rc=$?
    HYPERGPM_TIMEOUT_CHILD=''
    # A fast child can finish before the timer installs its signal handler.
    # Wait for that handshake so cancellation cannot orphan its sleep process.
    while [ ! -f "$capture_dir/timer-ready" ] && kill -0 "$HYPERGPM_TIMEOUT_WATCHDOG" 2>/dev/null; do
      command sleep 0.01
    done
    kill "$HYPERGPM_TIMEOUT_WATCHDOG" 2>/dev/null || true
    wait "$HYPERGPM_TIMEOUT_WATCHDOG" 2>/dev/null || true
    HYPERGPM_TIMEOUT_WATCHDOG=''
    [ ! -f "$capture_dir/expired" ] || rc=124
    [ ! -s "$capture_dir/out" ] || cat "$capture_dir/out"
    [ ! -s "$capture_dir/err" ] || cat "$capture_dir/err" >&2
    exit "$rc"
  )
}

output_has_transaction_error() {
  printf '%s\n' "$1" | grep -Eiq 'failed transaction|failure calling service|dead object|transaction failed'
}

platform_api() {
  local value
  value=$(getprop_safe ro.build.version.sdk)
  case "$value" in
    36|37) echo "$value" ;;
    *) echo unknown ;;
  esac
}

hyperos_major() {
  local value
  value=$(getprop_safe ro.mi.os.version.name)
  case "$value" in
    OS3|OS3.*|3|3.*) echo 3 ;;
    OS4|OS4.*|4|4.*) echo 4 ;;
    *) echo unknown ;;
  esac
}

device_region() {
  local value mod_device
  value=$(getprop_safe ro.miui.region | tr '[:lower:]' '[:upper:]')
  mod_device=$(getprop_safe ro.product.mod_device | tr '[:upper:]' '[:lower:]')
  case "$value:$mod_device" in
    CN:*|CHINA:*) echo cn ;;
    *:*_global|GLOBAL:*) echo global ;;
    *) echo unknown ;;
  esac
}

user_state() {
  local user="$1" value rc
  value=$(run_with_timeout "$QUERY_TIMEOUT_SECONDS" cmd activity get-started-user-state "$user" 2>&1)
  rc=$?
  case "$rc:${value%"$CR"}" in
    0:RUNNING_UNLOCKED) echo unlocked ;;
    0:RUNNING_LOCKED|0:RUNNING_UNLOCKING|0:BOOTING|0:STOPPING|0:SHUTDOWN|*:"User is not started: $user") echo locked ;;
    *:"Unknown command: get-started-user-state"|*:"Unknown command: 'get-started-user-state'"|1:|127:|255:)
      # Some vendor builds only implement the UserManager extension.
      value=$(run_with_timeout "$QUERY_TIMEOUT_SECONDS" cmd user is-user-unlocked "$user" 2>&1) \
        || { echo unknown; return; }
      case "${value%"$CR"}" in
        true|1) echo unlocked ;;
        false|0) echo locked ;;
        *) echo unknown ;;
      esac ;;
    *) echo unknown ;;
  esac
}

framework_resource_value() {
  local user="$1" resource_name="$2" out rc
  out=$(run_with_timeout "$QUERY_TIMEOUT_SECONDS" cmd overlay lookup --user "$user" \
    android "android:string/$resource_name" 2>/dev/null)
  rc=$?
  [ "$rc" -eq 0 ] || return 1
  printf '%s\n' "$out" | tr -d '\r' | tail -n 1
}

framework_component_resource_state() {
  local user="$1" resource_name="$2" value
  value=$(framework_resource_value "$user" "$resource_name" 2>/dev/null) || {
    echo unknown
    return
  }
  value=$(printf '%s' "$value" | sed 's/^[^=]*=[[:space:]]*//')
  if is_component_name "$value"; then
    echo configured
  elif [ -z "$value" ] || [ "$value" = null ]; then
    echo not_configured
  else
    echo unknown
  fi
}

framework_provider_array_state() {
  local user="$1" resource_name="$2" out rc value
  out=$(run_with_timeout "$QUERY_TIMEOUT_SECONDS" cmd overlay lookup --user "$user" \
    android "android:array/$resource_name" 2>/dev/null)
  rc=$?
  [ "$rc" -eq 0 ] || { echo unknown; return; }
  value=$(printf '%s\n' "$out" | tr -d '\r' | sed 's/^[^=]*=[[:space:]]*//' | tail -n 1)
  if printf '%s\n' "$value" | grep -Eq '[A-Za-z0-9_.-]+/[A-Za-z0-9_.$-]+'; then
    echo configured
  elif [ -z "$value" ] || [ "$value" = null ] || [ "$value" = '[]' ]; then
    echo not_configured
  else
    echo unknown
  fi
}

credential_feature_state() {
  local value rc
  value=$(run_with_timeout "$QUERY_TIMEOUT_SECONDS" pm has-feature android.software.credentials 2>/dev/null)
  rc=$?
  # PackageManager returns exit code 1 for a definitive negative response.
  case "$rc:${value%"$CR"}" in
    0:true) echo true ;;
    0:false|1:false) echo false ;;
    *) echo unknown ;;
  esac
}

build_stability() {
  local combined codename
  combined=$(printf '%s %s\n' "${1-$(getprop_safe ro.build.version.incremental)}" \
    "${2-$(getprop_safe ro.build.display.id)}" | tr '[:upper:]' '[:lower:]')
  case "$combined" in
    *beta*|*alpha*|*preview*|*canary*|*developer*|*dev*) echo beta; return ;;
  esac
  codename=$(getprop_safe ro.build.version.codename)
  case "$codename" in
    REL) case "$(getprop_safe ro.build.type):$(getprop_safe ro.build.tags)" in
      user:*release-keys*) echo stable ;;
      *) echo unknown ;;
    esac ;;
    '') echo unknown ;;
    *) echo beta ;;
  esac
}

profile_field() {
  local line="$1" wanted="$2" field value found=0
  # mksh interprets an unescaped pipe as pattern alternation.
  while :; do
    field=${line%%\|*}
    case "$field" in "$wanted="*) value=${field#*=}; found=$((found + 1)) ;; esac
    case "$line" in *'|'*) line=${line#*\|} ;; *) break ;; esac
  done
  [ "$found" -eq 1 ] || return 1
  printf '%s\n' "$value"
}

# Parse the data file exactly once. Prefer the first matching stability over "any".
select_platform_profile() {
  local os="${1-$(hyperos_major)}" api="${2-$(platform_api)}" stability="${3-$(build_stability)}"
  [ -f "$PROFILE_FILE" ] || return 1
  case "$os:$api" in 3:36|3:37|4:36|4:37) ;; *) return 1 ;; esac
  awk -F '[|]' -v os="$os" -v api="$api" -v stability="$stability" '
    /^#|^$/ { next }
    {
      for (k in field) delete field[k]
      sub(/\r$/, "")
      for (i=1; i<=NF; i++) {
        p=index($i,"="); if (!p) continue
        k=substr($i,1,p-1)
        if (k !~ /^(id|os|api|stability|status|auto_apply)$/) continue
        if (k in field) next
        field[k]=substr($i,p+1)
      }
      id=field["id"]; status=field["status"]; auto=field["auto_apply"]
      if (length(id)<3 || length(id)>64 || id !~ /^[a-z0-9][a-z0-9._-]*$/) next
      if ("os" field["os"] != "os" os || "api" field["api"] != "api" api) next
      if (status !~ /^(planned|reported|verified|unsupported)$/ || auto !~ /^(true|false)$/) next
      if (auto=="true" && status!="verified" &&
          !(id=="generic-os3-api36" && os==3 && api==36 && status=="reported")) next
      if (field["stability"]==stability) { best=$0; exit }
      if (field["stability"]=="any" && !best) best=$0
    }
    END { if (best) print best; else exit 1 }
  ' "$PROFILE_FILE"
}

platform_profile_id() {
  profile_field "${1-$(select_platform_profile)}" id || echo generic-observe
}

platform_profile_status() {
  profile_field "${1-$(select_platform_profile)}" status || echo planned
}

# One snapshot per command. Callers keep these variables local, never on disk.
load_platform() {
  route_api=$(platform_api)
  route_os=$(hyperos_major)
  route_incremental=$(getprop_safe ro.build.version.incremental)
  route_display=$(getprop_safe ro.build.display.id)
  route_stability=$(build_stability "$route_incremental" "$route_display")
  route_profile=$(select_platform_profile "$route_os" "$route_api" "$route_stability") || route_profile=''
  route_feature=$(credential_feature_state)
  route_auto=$(profile_field "$route_profile" auto_apply) || route_auto=false
}

read_policy_value() {
  local key="$1" policy_file="$CONF_DIR/policy.conf"
  [ -f "$policy_file" ] || return 1
  awk -F= -v wanted="$key" '
    /^[[:space:]]*#/ { next }
    $1 == wanted { count++; if (count == 1) value=substr($0, index($0, "=") + 1) }
    END { if (count == 1) { print value; exit 0 } if (count > 1) exit 2; exit 1 }
  ' "$policy_file"
}

requested_mode() {
  local explicit="${1:-}" configured feature auto_apply
  case "$explicit" in
    observe-only|conservative|force) echo "$explicit"; return ;;
    "") ;;
    *) echo invalid; return ;;
  esac

  configured=$(read_policy_value mode 2>/dev/null || true)
  case "$configured" in
    observe-only|conservative|force) echo "$configured"; return ;;
  esac

  feature=${2-$(credential_feature_state)}
  auto_apply=${3-$(profile_field "$(select_platform_profile)" auto_apply || echo false)}
  if [ "$feature" != false ] && [ "$auto_apply" = true ]; then
    echo conservative
  else
    echo observe-only
  fi
}

autofill_policy() {
  local configured
  configured=$(read_policy_value manage_autofill 2>/dev/null || true)
  case "$configured" in
    true|false|auto) echo "$configured" ;;
    *) echo auto ;;
  esac
}

cached_conflict_value() {
  local key="$1"
  plan_value "$CONFLICT_FILE" "$key" 2>/dev/null || true
}

# Read all fields from one opened file. A concurrent report may atomically
# publish another summary without changing the decision for this operation.
conflict_level() {
  local line status='' writers='' gms='' hook='' file="${1:-$CONFLICT_FILE}"
  [ -f "$file" ] || { echo unknown; return; }
  while IFS= read -r line; do
    case "$line" in
      scan_status=*) status=${line#*=} ;;
      settings_writers=*) writers=${line#*=} ;;
      gms_managers=*) gms=${line#*=} ;;
      deep_hooks=*) hook=${line#*=} ;;
    esac
  done < "$file"
  case "$writers:$gms:$hook" in
    *[!0-9:]*|:*|*:|*::*) echo unknown ;;
    0:0:0) [ "$status" = ok ] && echo none || echo unknown ;;
    *) echo ownership_unclear ;;
  esac
}

scan_conflicts_worker() {
  local work="$1" module file size id category count=0 files=0 skipped=0 per status=ok
  local writers=0 managers=0 hooks=0 overlays=0 writer_ids='' manager_ids='' hook_ids='' overlay_ids=''
  if [ ! -d "$MODULES_ROOT" ]; then
    status=unavailable
    : > "$work/modules"
  else
    # Read one extra entry so truncation cannot be mistaken for completeness.
    find "$MODULES_ROOT" -mindepth 1 -maxdepth 1 -type d 2> "$work/find-errors" \
      | head -n $((CONFLICT_MAX_MODULES + 1)) > "$work/modules"
    [ ! -s "$work/find-errors" ] || status=incomplete
  fi
  while IFS= read -r module; do
    count=$((count + 1))
    [ "$count" -le "$CONFLICT_MAX_MODULES" ] || { status=limit_reached; break; }
    case "$module" in "$MODULES_ROOT"/*) ;; *) status=incomplete; continue ;; esac
    [ -d "$module" ] && [ -r "$module" ] || { status=incomplete; continue; }
    [ ! -L "$module" ] && [ ! -e "$module/disable" ] && [ ! -e "$module/remove" ] || continue
    id=${module##*/}
    [ "$id" != hypergpm-router ] || continue
    case "$id" in ''|*[!A-Za-z0-9._-]*) id=unidentified ;; esac
    {
      for file in module.prop service.sh boot-completed.sh post-fs-data.sh action.sh uninstall.sh common.sh system.prop sepolicy.rule; do
        [ ! -f "$module/$file" ] || printf '%s\n' "$module/$file"
      done
      for file in "$module/bin" "$module/system"; do
        [ -d "$file" ] && [ ! -L "$file" ] || continue
        # Common media assets are not scripts. Keep unknown extensions and
        # extensionless commands in scope. Classify APK/JAR by path below.
        find "$file" -maxdepth 3 -type f ! -name '*.png' ! -name '*.jpg' ! -name '*.webp' \
          ! -name '*.ogg' ! -name '*.ttf' ! -name '*.otf' ! -name '*.woff2' \
          ! -name '*.mp3' ! -name '*.mp4' 2>> "$work/find-errors"
      done
    } | head -n $((CONFLICT_MAX_FILES_PER_MODULE + 1)) > "$work/files"
    [ ! -s "$work/find-errors" ] || status=incomplete
    per=0
    : > "$work/categories"
    while IFS= read -r file; do
      per=$((per + 1)); files=$((files + 1))
      if [ "$per" -gt "$CONFLICT_MAX_FILES_PER_MODULE" ] || [ "$files" -gt "$CONFLICT_MAX_FILES" ]; then
        status=limit_reached; break
      fi
      case "$file" in "$module"/*) ;; *) status=incomplete; continue ;; esac
      case "$file" in
        */system/framework/*|*/system/system_ext/*|*/system/product/*|*/system/vendor/*)
          echo overlay >> "$work/categories" ;;
      esac
      case "$file" in *.jar|*.apk) continue ;; esac
      if [ -L "$file" ] || [ ! -f "$file" ] || [ ! -r "$file" ]; then skipped=$((skipped + 1)); status=incomplete; continue; fi
      size=$(file_size "$file")
      case "$size" in ''|*[!0-9]*) skipped=$((skipped + 1)); status=incomplete; continue ;; esac
      if [ "$size" -gt "$CONFLICT_MAX_FILE_BYTES" ]; then skipped=$((skipped + 1)); status=incomplete; continue; fi
      # Bound content even if another process grows the file after stat.
      head -c "$CONFLICT_MAX_FILE_BYTES" "$file" | awk '
        /^[[:space:]]*#/ { next }
        { line=tolower($0)
          if (line ~ /credential_service|autofill_service/) setting=1
          if (line ~ /settings[[:space:]]+(--user[[:space:]]+[^[:space:]]+[[:space:]]+)?(put|delete|reset)[[:space:]]/) write=1
          if (line ~ /com[.]google[.]android[.]gms/) gms=1
          if (line ~ /freeze|disable|suspend|denylist|detach|(pm|cmd[[:space:]]+package)[[:space:]]+(enable|hide|unhide|uninstall|clear|set-enabled-setting)/) manager=1
          if (line ~ /hyperpasskey|lsposed|xposed|zygisk|system_server|kpm/) hook=1
          if (line ~ /credential|passkey|credman|fido/) credential=1
          if (line ~ /config_oemcredentialmanagerdialogcomponent|config_defaultcredentialmanagerhybridservice|credentialmanagerservice/) overlay=1 }
        END { if(setting && write) print "writer"; if(gms && manager) print "manager"
          if(hook && credential) print "hook"; if(overlay) print "overlay" }' >> "$work/categories"
    done < "$work/files"
    if [ ! -s "$work/categories" ]; then
      [ "$files" -le "$CONFLICT_MAX_FILES" ] || break
      continue
    fi
    sort -u "$work/categories" > "$work/unique" || return 1
    while IFS= read -r category; do
      case "$category" in
        writer) writers=$((writers + 1)); writer_ids="${writer_ids}${writer_ids:+,}$id" ;;
        manager) managers=$((managers + 1)); manager_ids="${manager_ids}${manager_ids:+,}$id" ;;
        hook) hooks=$((hooks + 1)); hook_ids="${hook_ids}${hook_ids:+,}$id" ;;
        overlay) overlays=$((overlays + 1)); overlay_ids="${overlay_ids}${overlay_ids:+,}$id" ;;
      esac
    done < "$work/unique"
    [ "$files" -le "$CONFLICT_MAX_FILES" ] || break
  done < "$work/modules"
  printf 'scan_status=%s\nsettings_writers=%s\ngms_managers=%s\ndeep_hooks=%s\nframework_overlays=%s\nmodules_scanned=%s\nfiles_scanned=%s\nentries_skipped=%s\n' \
    "$status" "$writers" "$managers" "$hooks" "$overlays" "$count" "$files" "$skipped" > "$work/summary"
  printf 'settings_writer_ids=%s\ngms_manager_ids=%s\ndeep_hook_ids=%s\nframework_overlay_ids=%s\n' \
    "${writer_ids:-none}" "${manager_ids:-none}" "${hook_ids:-none}" "${overlay_ids:-none}" > "$work/private"
}

scan_module_conflicts() {
  local report_mode="${1:-public}" work rc status
  case "$report_mode" in public|private|decision) ;; *) return 2 ;; esac
  work=$(mktemp -d "${HYPERGPM_TIMEOUT_DIR:-$DATA_DIR}/scan.XXXXXX") || return 1
  run_with_timeout "$CONFLICT_TOTAL_SECONDS" scan_conflicts_worker "$work" >/dev/null 2>&1
  rc=$?
  if [ "$rc" -ne 0 ]; then
    case "$rc" in 124|137|143) status=timeout ;; *) status=failed ;; esac
    printf 'scan_status=%s\nsettings_writers=0\ngms_managers=0\ndeep_hooks=0\nframework_overlays=0\n' "$status" > "$work/summary"
  fi
  printf 'scanned_at=%s\nboot_id=%s\nmodules_identity=%s\n' \
    "$(epoch_seconds)" "$(current_boot_id)" "$(modules_identity)" >> "$work/summary"
  # Each reader receives its own scan, independent of a concurrent report.
  if [ "$report_mode" = decision ]; then
    conflict_level "$work/summary"
  else
    sed '/^boot_id=/d; /^modules_identity=/d' "$work/summary"
    if [ "$report_mode" = private ] && [ -f "$work/private" ]; then cat "$work/private"; fi
  fi
  mv "$work/summary" "$CONFLICT_FILE" || rc=1
  rm -rf "$work"
  return "$rc"
}

modules_identity() {
  local value
  [ -d "$MODULES_ROOT" ] || { echo unavailable; return; }
  value=$(stat -c '%Y' "$MODULES_ROOT" 2>/dev/null || stat -f '%m' "$MODULES_ROOT" 2>/dev/null)
  case "$value" in ''|*[!0-9]*) echo unknown ;; *) echo "$value" ;; esac
}

list_users() {
  local out users
  out=$(run_with_timeout "$QUERY_TIMEOUT_SECONDS" cmd user list 2>/dev/null) || return 1
  output_has_transaction_error "$out" && return 1
  users=$(printf '%s\n' "$out" | sed -n 's/^[[:space:]]*UserInfo{\([0-9][0-9]*\):.*/\1/p' | sort -nu)
  [ -n "$users" ] || return 1
  printf '%s\n' "$users"
}

platform_identity() {
  sanitize_event_value "$route_api|$route_os|$route_stability|$route_incremental|$route_display"
}

gms_version_identity() {
  local user="${1:-0}" out
  out=$(run_with_timeout "$QUERY_TIMEOUT_SECONDS" cmd package list packages \
    -e --show-versioncode --user "$user" "$GMS_PKG" 2>/dev/null) || return 1
  output_has_transaction_error "$out" && return 1
  printf '%s\n' "$out" | awk '/^package:com[.]google[.]android[.]gms[[:space:]]/ {
    for (i=2;i<=NF;i++) if ($i ~ /^versionCode[:=][0-9]+$/) { print $i; found=1; exit }
  } END { if (!found) exit 1 }'
}

# All managed keys contain a component, a colon list, or the Android null marker.
# In particular, never turn an error printed with exit status 0 into a backup.
settings_get_once() {
  local user="$1" key="$2" out rest part
  out=$(run_with_timeout "$SETTINGS_TIMEOUT_SECONDS" settings get --user "$user" secure "$key" 2>&1) || return 1
  out=${out%"$CR"}
  case "$out" in
    ''|null) echo null; return ;;
    *[!A-Za-z0-9_./:\$-]*|:*|*:|*::*) return 1 ;;
  esac
  [ "${#out}" -le 16384 ] || return 1
  rest=$out
  while :; do
    part=${rest%%:*}
    is_component_name "$part" || return 1
    case "$rest" in *:*) rest=${rest#*:} ;; *) break ;; esac
  done
  printf '%s\n' "$out"
}

set_quick_check_result() {
  local result="$1" reason="$2" temporary_file
  [ "$(plan_value "$QUICK_CHECK_FILE" result)" != "$result" ] \
    || [ "$(plan_value "$QUICK_CHECK_FILE" reason)" != "$reason" ] || return 0
  temporary_file=$(mktemp "$STATE_DIR/quick.XXXXXX") || return 1
  printf 'result=%s\nreason=%s\n' "$result" "$reason" > "$temporary_file"
  mv "$temporary_file" "$QUICK_CHECK_FILE"
}

quick_check_reason() {
  plan_value "$QUICK_CHECK_FILE" reason 2>/dev/null || echo unavailable
}

# Never cache a skipped user or a value that changed after applying the plan.
# The caller supplies the same user set for the fingerprint and service checks.
fingerprint_snapshot() {
  local mode="$1" users="$2" user key value version state_file expected
  printf 'schema=3\nmode=%s\nfeature=%s\nplatform=%s\n' "$mode" "$route_feature" "$(platform_identity)"
  printf 'config=%s\n' "$(cksum "$MODDIR/module.prop" "$PROFILE_FILE" "$CONF_DIR/policy.conf" 2>/dev/null | awk '{print $1, $2}' | cksum)"
  echo "users=$(printf '%s' "$users" | tr '\n' ',')"
  echo "modules=$(modules_identity)"
  for user in $users; do
    state_file="$STATE_DIR/user_${user}.last"
    [ -f "$state_file" ] && [ ! -f "$STATE_DIR/user_${user}.txn" ] && [ "$(user_state "$user")" = unlocked ] || return 1
    version=$(gms_version_identity "$user") || return 1
    echo "gms_$user=$version"
    for key in credential_service credential_service_primary autofill_service; do
      value=$(settings_get_once "$user" "$key") || return 1
      expected=$(plan_value "$state_file" "$key") || return 1
      [ "$value" = "${expected:-null}" ] || return 1
      printf 'user_%s_%s=%s\n' "$user" "$key" "$value"
    done
  done
}

validate_cached_services() {
  local user providers rest component out standard system autofill
  for user in $1; do
    providers=$(plan_value "$FINGERPRINT_FILE" "user_${user}_credential_service") || return 1
    autofill=$(plan_value "$FINGERPRINT_FILE" "user_${user}_autofill_service") || return 1
    out=$(query_services "$user" "$CREDENTIAL_PROVIDER_ACTION") || return 1
    standard=$(printf '%s\n' "$out" | validated_services "$CREDENTIAL_PROVIDER_PERMISSION" | tr '\n' ':')
    system=''
    rest=$providers
    while [ -n "$rest" ]; do
      component=${rest%%:*}
      case "$rest" in *:*) rest=${rest#*:} ;; *) rest='' ;; esac
      case "$component" in "$GMS_PKG"/*) ;; *) continue ;; esac
      case ":$standard" in *":$component:"*) continue ;; esac
      if [ -z "$system" ]; then
        out=$(query_services "$user" "$SYSTEM_CREDENTIAL_PROVIDER_ACTION") || return 1
        system=$(printf '%s\n' "$out" | validated_services "$CREDENTIAL_PROVIDER_PERMISSION" | tr '\n' ':')
      fi
      case ":$system" in *":$component:"*) ;; *) return 1 ;; esac
    done
    case "$autofill" in
      "$GMS_PKG"/*)
        out=$(query_services "$user" "$AUTOFILL_SERVICE_ACTION") || return 1
        service_permission_in_details "$out" "$autofill" "$AUTOFILL_SERVICE_PERMISSION" || return 1 ;;
    esac
  done
}

save_route_fingerprint() {
  local snapshot temporary_file
  snapshot=$(fingerprint_snapshot "$1" "$2") || { rm -f "$FINGERPRINT_FILE"; return 0; }
  temporary_file=$(mktemp "$STATE_DIR/fingerprint.XXXXXX") || return 1
  printf '%s\n' "$snapshot" > "$temporary_file" && mv "$temporary_file" "$FINGERPRINT_FILE"
}

quick_route_check() {
  local mode="$1" users="$2" snapshot
  [ -f "$FINGERPRINT_FILE" ] || { set_quick_check_result changed fingerprint_missing; return 1; }
  [ "$(plan_value "$FINGERPRINT_FILE" schema)" = 3 ] \
    || { set_quick_check_result changed fingerprint_schema; return 1; }
  snapshot=$(fingerprint_snapshot "$mode" "$users") \
    || { set_quick_check_result changed environment_unreadable_or_changed; return 1; }
  if [ "$snapshot" = "$(cat "$FINGERPRINT_FILE")" ] && validate_cached_services "$users"; then
    set_quick_check_result stable fingerprint_match
    return 0
  fi
  set_quick_check_result changed environment_or_route_changed
  return 1
}

settings_get() {
  local attempt=1
  while [ "$attempt" -le 3 ]; do
    settings_get_once "$@" && return 0
    log_event settings_get secure "$1" "$attempt" 1 failed "$2"
    attempt=$((attempt + 1))
    [ "$attempt" -gt 3 ] || sleep 1
  done
  return 1
}

# Refuse to overwrite a newer selection. Only retry transport failures if
# the old value is still present. Never retry a successful but rewritten put.
settings_operation() {
  local operation="$1" user="$2" key="$3" value="$4" expected="${5:-null}"
  local attempt=1 out rc actual
  while [ "$attempt" -le 3 ]; do
    actual=$(settings_get "$user" "$key") || return 1
    if [ "$actual" != "$expected" ]; then
      log_event "settings_$operation" secure "$user" "$attempt" 1 changed_before_write "$key"
      return 2
    fi
    [ "$actual" != "$value" ] || return 0
    if [ "$attempt" -eq 1 ] && [ "${6:-}" = journal ]; then
      journal_key "$user" "$key" "$expected" "$value" || return 1
    fi
    if [ "$operation" = put ]; then
      out=$(run_with_timeout "$SETTINGS_TIMEOUT_SECONDS" settings put --user "$user" secure "$key" "$value" 2>&1)
    else
      out=$(run_with_timeout "$SETTINGS_TIMEOUT_SECONDS" settings delete --user "$user" secure "$key" 2>&1)
    fi
    rc=$?
    if [ "$rc" -eq 0 ] && ! output_has_transaction_error "$out"; then
      actual=$(settings_get "$user" "$key") || return 1
      if [ "$actual" = "$value" ]; then
        log_event "settings_$operation" secure "$user" "$attempt" 0 ok "$key"
        return 0
      fi
      log_event "settings_$operation" secure "$user" "$attempt" 1 readback_mismatch "$key"
      return 2
    fi
    log_event "settings_$operation" secure "$user" "$attempt" "$rc" failed "$key"
    output_has_transaction_error "$out" || return 1
    attempt=$((attempt + 1))
    [ "$attempt" -gt 3 ] || sleep 1
  done
  return 1
}

settings_put() { settings_operation put "$@"; }
settings_delete() { settings_operation delete "$1" "$2" null "$3"; }

is_component_name() {
  case "$1" in
    */*/*|/*|*/|*[!A-Za-z0-9_./\$-]*) return 1 ;;
    */*) case "${1%%/*}" in *'$'*) return 1 ;; esac ;;
    *) return 1 ;;
  esac
}

append_unique_component() {
  local list="$1" comp="$2"
  [ -z "$comp" ] && { echo "$list"; return; }
  case ":$list:" in
    *":$comp:"*) echo "$list" ;;
    ::) echo "$comp" ;;
    *) echo "$list:$comp" ;;
  esac
}

component_count() {
  local rest="$1" count=0
  while [ -n "$rest" ]; do
    count=$((count + 1))
    case "$rest" in *:*) rest=${rest#*:} ;; *) break ;; esac
  done
  echo "$count"
}

append_bounded_component() {
  local list="$1" comp="$2" max_count="$3" candidate
  is_component_name "$comp" || { echo "$list"; return; }
  candidate=$(append_unique_component "$list" "$comp")
  if [ "${#candidate}" -le "$MAX_PROVIDER_VALUE_BYTES" ] && [ "$(component_count "$candidate")" -le "$max_count" ]; then
    echo "$candidate"
  else
    echo "$list"
  fi
}

# Query by action and package. An explicit component (-n) can also resolve
# services whose intent filters no longer advertise the requested action.
query_services() {
  local user="$1" action="$2" format="${3:-details}" out rc attempt=1
  if [ "$format" = brief ]; then
    set -- --brief --components --user "$user" -a "$action"
  else
    set -- --user "$user" -a "$action" -p "$GMS_PKG"
  fi
  while [ "$attempt" -le 2 ]; do
    out=$(run_with_timeout "$QUERY_TIMEOUT_SECONDS" cmd package query-services "$@" 2>&1)
    rc=$?
    if [ "$rc" -eq 0 ] && ! output_has_transaction_error "$out"; then
      printf '%s\n' "$out"
      return 0
    fi
    log_event provider_query package "$user" "$attempt" "$rc" failed "$action"
    [ "$rc" -ne 124 ] && [ "$attempt" -lt 2 ] || return 1
    attempt=$((attempt + 1))
    sleep 1
  done
}

# Interpret name, permission, availability and (for dumps) action together in
# one ServiceInfo. Ignore the nested ApplicationInfo, which has its own name.
validated_services() {
  awk -v pkg="$GMS_PKG" -v permission="$1" -v action="${2:-}" '
    function finish(   cls) {
      if (!active || invalid || !permitted || (action != "" && !declared)) return
      if (name !~ /^[A-Za-z0-9_.$-]+$/ || length(name)>1024) return
      cls=name
      if (index(cls, pkg ".")==1) cls=substr(cls, length(pkg)+1)
      else if (substr(cls,1,1)!="." && !packaged) return
      if (length(cls)>1 && !seen[cls]++) print pkg "/" cls
    }
    /^[[:space:]]*(Service|ResolveInfo) #[0-9]+:|^[[:space:]]*ServiceInfo:/ {
      finish(); active=1; name=""; invalid=permitted=declared=packaged=0; next
    }
    /^[[:space:]]*ApplicationInfo:/ { finish(); active=0; next }
    active {
      line=$0
      sub(/^[[:space:]]+/, "", line); sub(/[[:space:]]+$/, "", line)
      if (line ~ /(^|[[:space:]])(enabled|exported)[=:][[:space:]]*false([[:space:]]|$)/) invalid=1
      if (!match(line,/^(name|packageName|permission|action)[=:][[:space:]]*/)) next
      field=substr(line,1,RLENGTH); sub(/[=:].*$/, "", field)
      value=substr(line,RLENGTH+1)
      if (field=="name") { if (name!="") invalid=1; name=value }
      if (field=="packageName") { if (value!=pkg) invalid=1; packaged=1 }
      if (field=="permission") { if (value!=permission) invalid=1; permitted=1 }
      if (field=="action" && value==action) declared=1
    }
    END { finish() }'
}

service_permission_in_details() {
  printf '%s\n' "$1" | validated_services "$3" "${4:-}" | grep -Fxq "$2"
}

dump_declares_service() {
  service_permission_in_details "$1" "$2" "$4" "$3"
}

gms_package_state() {
  local user="$1" out
  if gms_version_identity "$user" >/dev/null; then echo visible; return; fi
  out=$(run_with_timeout "$QUERY_TIMEOUT_SECONDS" pm path --user "$user" "$GMS_PKG" 2>/dev/null) \
    || { echo missing; return; }
  case "$out" in package:/*) ;; *) echo missing; return ;; esac
  out=$(run_with_timeout "$QUERY_TIMEOUT_SECONDS" pm list packages --user "$user" -d "$GMS_PKG" 2>/dev/null) \
    || { echo unknown; return; }
  if output_has_transaction_error "$out"; then echo unknown
  elif printf '%s\n' "$out" | grep -Fxq "package:$GMS_PKG"; then echo disabled
  elif [ -z "$out" ] || ! printf '%s\n' "$out" | grep -qv '^package:'; then echo visible
  else echo unknown; fi
}

build_gms_provider_list() {
  local providers="$1" list='' provider
  for provider in $providers; do
    [ "$provider" != "$GMS_PASSKEY_COMPONENT" ] || list="$provider"
  done
  for provider in $providers; do
    [ "$provider" != "$GMS_PASSKEY_COMPONENT" ] || continue
    list=$(append_bounded_component "$list" "$provider" "$MAX_GMS_PROVIDERS")
  done
  echo "$list"
}

# Results belong to the current user only. At most one package dump is used
# for failed queries, and an explicit denial is never replaced by a dump.
load_services() {
  local user="$1" want_autofill="${2:-yes}" standard system autofill='' dump='' provider
  local standard_failed=0 system_failed=0 autofill_failed=0
  service_state=$(gms_package_state "$user")
  service_query=failed service_providers='' service_autofill='' service_complete=1
  [ "$service_state" = visible ] || return 0
  standard=$(query_services "$user" "$CREDENTIAL_PROVIDER_ACTION") || standard_failed=1
  system=$(query_services "$user" "$SYSTEM_CREDENTIAL_PROVIDER_ACTION") || system_failed=1
  if [ "$want_autofill" = yes ]; then
    autofill=$(query_services "$user" "$AUTOFILL_SERVICE_ACTION") || autofill_failed=1
  fi
  if [ "$standard_failed$system_failed$autofill_failed" != 000 ]; then
    service_complete=0
    if [ "${HYPERGPM_ALLOW_PACKAGE_DUMP:-1}" = 1 ]; then
      dump=$(run_with_timeout "$QUERY_TIMEOUT_SECONDS" dumpsys package "$GMS_PKG" 2>/dev/null) || dump=''
    fi
  fi
  service_providers=$(printf '%s\n%s\n' "$standard" "$system" | validated_services "$CREDENTIAL_PROVIDER_PERMISSION")
  if [ -n "$service_providers" ]; then
    service_query=supported
  elif [ "$standard_failed" = 1 ] && dump_declares_service "$dump" "$GMS_PASSKEY_COMPONENT" \
    "$CREDENTIAL_PROVIDER_ACTION" "$CREDENTIAL_PROVIDER_PERMISSION"; then
    service_providers=$GMS_PASSKEY_COMPONENT
    service_query=fallback
  fi
  [ -z "$service_providers" ] || service_state=ready
  [ "$want_autofill" = yes ] || return 0
  for provider in $(printf '%s\n' "$autofill" | validated_services "$AUTOFILL_SERVICE_PERMISSION"); do
    [ -n "$service_autofill" ] || service_autofill=$provider
    [ "$provider" != "$GMS_AUTOFILL_COMPONENT" ] || service_autofill=$provider
  done
  if [ "$autofill_failed" = 1 ] && dump_declares_service "$dump" "$GMS_AUTOFILL_COMPONENT" \
    "$AUTOFILL_SERVICE_ACTION" "$AUTOFILL_SERVICE_PERMISSION"; then
    service_autofill=$GMS_AUTOFILL_COMPONENT
  fi
}

discover_xiaomi_credential_providers() {
  local user="${1:-0}"
  {
    query_services "$user" "$CREDENTIAL_PROVIDER_ACTION" brief || true
    query_services "$user" "$SYSTEM_CREDENTIAL_PROVIDER_ACTION" brief || true
  } | grep -Eo '(com\.(fido|miui|xiaomi)[A-Za-z0-9_.-]*)/[A-Za-z0-9_.$-]+' | sort -u
}

# A preserved setting is not ours. Capture its current value only when we
# actually start managing it, including upgrades from an over-broad v1 backup.
backup_settings_once() {
  local plan="$2" key tmp schema action value target had=0
  local file="$BACKUP_DIR/user_${1}.secure" old="$STATE_DIR/user_${1}.last"
  schema=2
  if [ -f "$file" ]; then
    schema=$(plan_value "$file" schema) || schema=legacy
    if [ "$schema" = legacy ]; then
      # Never overwrite an unreadable or incomplete legacy backup.
      for key in credential_service credential_service_primary autofill_service; do
        plan_value "$file" "$key" >/dev/null || return 1
      done
    fi
  fi
  case "$schema" in
    legacy) return 0 ;;
    2) ;;
    *) return 1 ;;
  esac
  tmp=$(mktemp "$BACKUP_DIR/backup.XXXXXX") || return 1
  printf 'schema=2\n' > "$tmp" || { rm -f "$tmp"; return 1; }
  for key in credential_service credential_service_primary autofill_service; do
    if [ -f "$old" ] && ownership_key_managed "$old" "$key"; then
      [ "$(plan_value "$file" "${key}_backed_up")" = 1 ] || { rm -f "$tmp"; return 1; }
      value=$(plan_value "$file" "$key") || { rm -f "$tmp"; return 1; }
    else
      if [ "$key" = autofill_service ]; then
        action=$(plan_value "$plan" autofill_action)
        target=$(plan_value "$plan" gms_autofill_provider)
      else
        action=$(plan_value "$plan" "${key}_action")
        target=$(plan_value "$plan" "target_$key")
      fi
      [ "$action" = set ] || continue
      value=$(plan_value "$plan" "current_$key") || { rm -f "$tmp"; return 1; }
      [ "$value" != "$target" ] || continue
    fi
    printf '%s=%s\n%s_backed_up=1\n' "$key" "$value" "$key" >> "$tmp" || { rm -f "$tmp"; return 1; }
    had=1
  done
  if [ "$had" = 0 ] || { [ -f "$file" ] && cmp -s "$tmp" "$file"; }; then
    rm -f "$tmp"
  else
    mv "$tmp" "$file"
  fi
}

plan_value() {
  local file="$1" key="$2" line
  [ -f "$file" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in "$key="*) printf '%s\n' "${line#*=}"; return 0 ;; esac
  done < "$file"
  return 1
}

is_oem_provider() {
  # Only replace known OEM packages. Class names can contain "Xiaomi" in
  # legitimate third-party providers (for example, an import service).
  case "${1%%/*}" in
    com.miui.*|com.xiaomi.*|com.fido.asm|com.fido.asm.*|com.mipass|com.mipass.*) return 0 ;;
    *) return 1 ;;
  esac
}

write_failure_class() {
  local tmp
  tmp=$(mktemp "$STATE_DIR/failure.XXXXXX") || return 1
  printf '%s\n' "$1" > "$tmp"
  mv "$tmp" "$STATE_DIR/last-failure-class"
}

stored_failure_class() {
  local value
  value=$(sed -n '1p' "$STATE_DIR/last-failure-class" 2>/dev/null)
  case "$value" in
    settings_rewritten_by_oem|deep_oem_hybrid_restriction|no_create_options|settings_binder_transient|unknown|none) echo "$value" ;;
    *) echo none ;;
  esac
}

failure_evidence_for_route() {
  if [ "${HYPERGPM_BOOT_PATH:-0}" = 1 ]; then
    stored_failure_class
  else
    classify_recent_failure
  fi
}

# One user, one set of reads. Nothing from the plan is evaluated as shell.
plan_google_route_for_user() {
  local user="$1" mode="$2" plan_file="$3" feature="${4-}" reason="${5-}" failure="${6-}"
  local state action=apply key old value owned current='' current_primary='' current_autofill=''
  local credential_key_state=present primary_key_state=present autofill_key_state=present
  local credential_action=preserve primary_action=preserve autofill_action=preserve
  local primary='' newlist='' removed='' kept=0 rest provider candidate autofill_mode want_autofill=no
  local autofill_reason=not_requested service_state service_query service_providers service_autofill='' service_complete=0
  old="$STATE_DIR/user_${user}.last"
  state=$(user_state "$user")
  if [ "$state" != unlocked ]; then
    action=skip
    case "$state" in locked) reason=user_locked ;; *) reason=user_state_unknown ;; esac
  elif [ -f "$STATE_DIR/user_${user}.txn" ]; then
    action=skip
    reason=pending_transaction_recovery
  elif [ "$mode" = observe-only ]; then
    action=observe
    reason=${reason:-compatibility_mode_observe_only}
  else
    [ -n "$feature" ] || feature=$(credential_feature_state)
    if [ "$feature" = false ]; then
      action=blocked
      reason=credential_feature_unavailable
    else
      [ -n "$failure" ] || failure=$(failure_evidence_for_route)
      if [ "$failure" = deep_oem_hybrid_restriction ]; then
        action=blocked
        reason=deep_oem_hybrid_restriction
      fi
    fi
  fi

  if [ "$action" = apply ]; then
    reason=capability_gated_settings_route
    for key in credential_service credential_service_primary autofill_service; do
      if ! value=$(settings_get "$user" "$key"); then
        if [ "${HYPERGPM_BOOT_PATH:-0}" = 1 ] && [ -f "$old" ] && ownership_key_managed "$old" "$key"; then
          action=skip
          reason=owned_setting_unreadable
        fi
        case "$key" in
          credential_service) credential_key_state=unsupported; credential_action=unsupported ;;
          credential_service_primary) primary_key_state=unsupported; primary_action=unsupported ;;
          autofill_service) autofill_key_state=unsupported; autofill_action=unsupported
            autofill_reason=setting_not_supported_or_not_readable ;;
        esac
        continue
      fi
      [ "$value" != null ] || value=''
      case "$key" in
        credential_service) current=$value ;;
        credential_service_primary) current_primary=$value ;;
        autofill_service) current_autofill=$value ;;
      esac
      if { [ "$mode" = conservative ] || [ "${HYPERGPM_BOOT_PATH:-0}" = 1 ]; } \
        && [ -f "$old" ] && ownership_key_managed "$old" "$key"; then
        if ! owned=$(plan_value "$old" "$key") || [ "$value" != "$owned" ]; then
          action=skip
          reason=selection_changed_since_last_apply
        fi
      fi
    done
  else
    credential_key_state=not_read primary_key_state=not_read autofill_key_state=not_read
  fi

  if [ "$action" = apply ]; then
    case "$credential_key_state:$primary_key_state" in
      unsupported:unsupported) action=blocked; reason=credential_settings_unsupported ;;
      present:present) ;;
      *) if [ "$mode" = force ]; then reason=force_partial_setting_support
         else action=blocked; reason=required_credential_setting_unsupported; fi ;;
    esac
  fi

  if [ "$action" = apply ]; then
    autofill_mode=$(autofill_policy)
    if [ "$autofill_key_state" = present ]; then
      case "$autofill_mode:$mode:$current_autofill" in
        false:*) autofill_reason=autofill_disabled_by_policy ;;
        true:*|*:force:*) want_autofill=yes; autofill_reason=explicit_policy ;;
        *:*:) want_autofill=yes; autofill_reason=no_existing_autofill ;;
        *:*:com.google.android.gms/*) want_autofill=yes; autofill_reason=refresh_existing_google_autofill ;;
        *)
          if is_oem_provider "$current_autofill"; then
            want_autofill=yes; autofill_reason=replace_oem_autofill
          else
            autofill_reason=preserve_third_party_autofill
          fi ;;
      esac
    fi
    load_services "$user" "$want_autofill"
    newlist=$(build_gms_provider_list "$service_providers")
    primary=${newlist%%:*}
    if [ -z "$primary" ]; then
      action=blocked
      case "$service_state" in
        disabled) reason=gms_disabled ;;
        missing) reason=gms_missing ;;
        *) if [ "$service_complete" = 1 ] && [ "$service_state" = visible ]; then
             reason=no_valid_credential_service
           else reason=provider_missing_or_invalid; fi ;;
      esac
    fi
  fi

  if [ "$action" = apply ]; then
    rest=$current
    while [ -n "$rest" ]; do
      provider=${rest%%:*}
      case "$rest" in *:*) rest=${rest#*:} ;; *) rest='' ;; esac
      case "$provider" in "$GMS_PKG"/*) continue ;; esac
      if is_oem_provider "$provider"; then
        removed=$(append_unique_component "$removed" "$provider")
        continue
      fi
      case ":$newlist:" in *":$provider:"*) continue ;; esac
      candidate=$(append_bounded_component "$newlist" "$provider" "$MAX_ENABLED_PROVIDERS")
      if [ "$candidate" = "$newlist" ]; then
        action=blocked
        reason=provider_list_limit
        break
      fi
      newlist=$candidate
      kept=$((kept + 1))
    done
  fi

  if [ "$action" = apply ]; then
    [ "$credential_key_state" != present ] || credential_action='set'
    [ "$primary_key_state" != present ] || primary_action='set'
    if [ "$want_autofill" = yes ]; then
      if [ -n "$service_autofill" ]; then autofill_action='set'
      else autofill_reason=gms_autofill_missing_or_invalid; service_complete=0; fi
    fi
    [ "$credential_key_state:$primary_key_state:$autofill_key_state" = present:present:present ] || service_complete=0
  else
    newlist=$current primary=$current_primary removed='' kept=0
  fi
  # All values are enums, integers or validated single-line components.
  printf '%s\n' "user=$user" "mode=$mode" "user_state=$state" "action=$action" "reason=$reason" \
    "credential_provider=$primary" "current_credential_service=$current" "target_credential_service=$newlist" \
    "credential_service_action=$credential_action" "credential_service_state=$credential_key_state" \
    "current_credential_service_primary=$current_primary" "target_credential_service_primary=$primary" \
    "credential_service_primary_action=$primary_action" "credential_service_primary_state=$primary_key_state" \
    "removed_providers=$removed" "kept_provider_count=$kept" "current_autofill_service=$current_autofill" \
    "gms_autofill_provider=$service_autofill" "autofill_action=$autofill_action" \
    "autofill_service_state=$autofill_key_state" "autofill_reason=$autofill_reason" \
    "cacheable=$service_complete" > "$plan_file"
}

print_route_plan_file() {
  awk -F= '
    { v[$1]=$2 }
    END {
      print "user=" v["user"] " mode=" v["mode"] " action=" v["action"]
      print "reason=" v["reason"]
      if (v["action"] != "apply") exit
      for (i=1;i<=2;i++) {
        k=i==1 ? "credential_service" : "credential_service_primary"
        print k " action=" v[k "_action"] " state=" v[k "_state"] ": " v["current_" k] " -> " v["target_" k]
      }
      print "removed_providers=" v["removed_providers"]
      print "autofill_action=" v["autofill_action"] " state=" v["autofill_service_state"] " reason=" v["autofill_reason"]
      target=v["autofill_action"]=="set" ? v["gms_autofill_provider"] : v["current_autofill_service"]
      print "autofill_service: " v["current_autofill_service"] " -> " target
    }' "$1"
}

# Shared policy gate for plan, status and apply. An explicit mode can override
# a pause or a conflict, but never a locked user or a missing platform feature.
resolve_route_mode() {
  local explicit="$1" level="$2"
  route_mode=$(requested_mode "$explicit" "$route_feature" "$route_auto")
  route_reason=''
  [ "$route_mode" != invalid ] || return 2
  if [ -z "$explicit" ] && [ -f "$STATE_DIR/restore-paused" ]; then
    route_mode=observe-only route_reason=restored_by_user
  elif [ -z "$explicit" ] && [ "$level" != none ]; then
    route_mode=observe-only route_reason=module_conflict_$level
  elif [ "$route_feature" = false ]; then
    route_reason=credential_feature_unavailable
  elif [ "$route_mode" = observe-only ]; then
    route_reason=compatibility_mode_observe_only
  fi
  return 0
}

show_route_plan() {
  local explicit="${1:-}" users user plan_file rc=0 failure=none level
  local route_api route_os route_incremental route_display route_stability route_profile route_feature route_auto route_mode route_reason
  users=$(list_users) || { echo 'Android user list unavailable' >&2; return 1; }
  load_platform
  level=$(scan_module_conflicts decision 2>/dev/null) || level=unknown
  resolve_route_mode "$explicit" "$level" || { echo "invalid mode: $explicit" >&2; return 2; }
  [ "$route_mode" = observe-only ] || failure=$(failure_evidence_for_route)
  plan_file=$(mktemp "${HYPERGPM_TIMEOUT_DIR:-$DATA_DIR}/plan.XXXXXX") || return 1
  for user in $users; do
    if plan_google_route_for_user "$user" "$route_mode" "$plan_file" "$route_feature" "$route_reason" "$failure"; then
      print_route_plan_file "$plan_file" || rc=1
    else rc=1; fi
  done
  rm -f "$plan_file"
  return "$rc"
}

restore_key_value() {
  local user="$1" key="$2" value="$3" expected="$4"
  case "$value" in
    ""|null) settings_delete "$user" "$key" "$expected" ;;
    *) settings_put "$user" "$key" "$value" "$expected" ;;
  esac
}

record_route_ownership() {
  local user="$1" credential_managed="$2" credential="$3" primary_managed="$4" primary="$5"
  local autofill_managed="$6" autofill="$7" reason="${8:-route_apply}"
  local state_file="$STATE_DIR/user_${user}.last" temporary_file
  temporary_file="$state_file.tmp.$$"
  printf '%s\n' "credential_service_managed=$credential_managed" "credential_service=$credential" \
    "credential_service_primary_managed=$primary_managed" "credential_service_primary=$primary" \
    "autofill_managed=$autofill_managed" "autofill_service=$autofill" \
    "transaction_id=$(plan_value "$STATE_DIR/user_${user}.txn" transaction_id 2>/dev/null || true)" \
    "applied_at=$(epoch_seconds)" "reason=$(sanitize_event_value "$reason")" \
    > "$temporary_file" 2>/dev/null || return 1
  mv "$temporary_file" "$state_file" 2>/dev/null || return 1
  secure_state_file "$state_file"
  return 0
}

ownership_key_managed() {
  local state_file="$1" key="$2" managed
  case "$key" in
    autofill_service)
      managed=$(plan_value "$state_file" autofill_managed)
      [ -n "$managed" ] || managed=0
      ;;
    *)
      managed=$(plan_value "$state_file" "${key}_managed")
      [ -n "$managed" ] || managed=1
      ;;
  esac
  case "$managed" in 1) return 0 ;; *) return 1 ;; esac
}

restore_settings() {
  local mode="${1:-safe}" rc
  case "$mode" in safe|force) ;; *) return 2 ;; esac
  acquire_apply_lock restore || return 1
  # Persist intent first, even if one profile is still locked.
  : > "$STATE_DIR/restore-paused" && restore_settings_locked "$mode"
  rc=$?
  release_apply_lock
  return "$rc"
}

restore_settings_locked() {
  local restore_mode="${1:-safe}" user backup_file state_file key original last current user_rc rc users
  case "$restore_mode" in safe|force) ;; *) return 2 ;; esac
  rc=0
  users=$(list_users) || return 1
  for user in $users; do
    recover_user_transaction "$user" || { rc=1; continue; }
    backup_file="$BACKUP_DIR/user_${user}.secure"
    state_file="$STATE_DIR/user_${user}.last"
    [ -f "$backup_file" ] && [ -f "$state_file" ] || continue
    [ "$(user_state "$user")" = unlocked ] || { rc=1; continue; }
    user_rc=0
    for key in credential_service credential_service_primary autofill_service; do
      ownership_key_managed "$state_file" "$key" || continue
      if [ "$(plan_value "$backup_file" schema)" = 2 ] \
        && [ "$(plan_value "$backup_file" "${key}_backed_up")" != 1 ]; then user_rc=1; continue; fi
      original=$(plan_value "$backup_file" "$key") || { user_rc=1; continue; }
      last=$(plan_value "$state_file" "$key") || { user_rc=1; continue; }
      current=$(settings_get "$user" "$key") || { user_rc=1; continue; }
      if [ "$current" != "$last" ]; then
        if [ "$restore_mode" = safe ]; then
          log_event restore secure "$user" 1 0 skipped_user_changed "$key"
          continue
        fi
        log_event restore secure "$user" 1 0 force_user_changed "$key"
      fi
      if restore_key_value "$user" "$key" "$original" "$current"; then
        log_event restore secure "$user" 1 0 restored "$key"
      else
        user_rc=1
      fi
    done
    if [ "$user_rc" -eq 0 ]; then
      rm -f "$backup_file" "$state_file" 2>/dev/null || true
    else
      rc=1
    fi
  done
  rm -f "$FINGERPRINT_FILE" "$QUICK_CHECK_FILE" 2>/dev/null || true
  return "$rc"
}

current_pid() {
  local line
  if [ -r /proc/self/stat ]; then
    IFS= read -r line < /proc/self/stat
    HYPERGPM_CURRENT_PID=${line%% *}
  else
    local pid_file
    pid_file=$(mktemp "$DATA_DIR/pid.XXXXXX") || return 1
    sh -c 'echo "$PPID"' > "$pid_file"
    IFS= read -r HYPERGPM_CURRENT_PID < "$pid_file"
    rm -f "$pid_file"
  fi
}

process_identity() {
  local line
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  if [ -r "/proc/$1/stat" ]; then
    IFS= read -r line < "/proc/$1/stat" || return 1
    line=${line##*) }
    printf '%s\n' "$line" | awk '{ print $20 }'
  else
    ps -p "$1" -o lstart= 2>/dev/null
  fi
}

acquire_apply_lock() {
  local owner_type="${1:-manual}" max_wait="${2:-${HYPERGPM_LOCK_WAIT_SECONDS:-5}}"
  local attempt=0 owner identity recorded token pid claim live
  case "$max_wait" in ''|*[!0-9]*) max_wait=5 ;; esac
  [ "$max_wait" -le 30 ] || max_wait=30
  current_pid || return 1
  pid=$HYPERGPM_CURRENT_PID
  token=$(mktemp "$DATA_DIR/lock-claim.$pid.XXXXXX") || return 1
  process_identity "$pid" > "$token"
  while [ "$attempt" -le "$max_wait" ]; do
    if mkdir "$APPLY_LOCK_DIR" 2>/dev/null; then
      ln "$token" "$APPLY_LOCK_DIR/owner" || { rm -f "$token"; rmdir "$APPLY_LOCK_DIR"; return 1; }
      printf '%s\n' "$pid" > "$APPLY_LOCK_DIR/pid"
      process_identity "$pid" > "$APPLY_LOCK_DIR/identity"
      printf '%s\n' "$owner_type" > "$APPLY_LOCK_DIR/type"
      HYPERGPM_LOCK_TOKEN=$token
      return 0
    fi
    owner=$(cat "$APPLY_LOCK_DIR/pid" 2>/dev/null)
    recorded=$(cat "$APPLY_LOCK_DIR/identity" 2>/dev/null)
    identity=$(process_identity "$owner")
    # Claims exist before mkdir. A live initializing owner prevents reaping;
    # after a crash, an empty directory can be reclaimed without guessing age.
    if [ -z "$owner" ]; then
      live=0
      for claim in "$DATA_DIR"/lock-claim.*; do
        [ -f "$claim" ] && [ "$claim" != "$token" ] || continue
        owner=${claim##*/lock-claim.}; owner=${owner%%.*}
        if kill -0 "$owner" 2>/dev/null && [ "$(cat "$claim")" = "$(process_identity "$owner")" ]; then
          live=1
        else rm -f "$claim"; fi
      done
      owner=''
      if [ "$live" -eq 0 ] && mkdir "$APPLY_LOCK_DIR/reaper" 2>/dev/null; then
        if [ -s "$APPLY_LOCK_DIR/pid" ]; then
          rmdir "$APPLY_LOCK_DIR/reaper" 2>/dev/null || true
        else rm -rf "$APPLY_LOCK_DIR"; fi
      fi
    fi
    if [ -n "$owner" ] && { ! kill -0 "$owner" 2>/dev/null \
      || { [ -n "$recorded" ] && [ -n "$identity" ] && [ "$recorded" != "$identity" ]; }; }; then
      # One reaper owns this directory until it is removed. Never reap an
      # uninitialized lock: its creator could still be writing the owner record.
      if mkdir "$APPLY_LOCK_DIR/reaper" 2>/dev/null; then
        if [ "$(cat "$APPLY_LOCK_DIR/pid" 2>/dev/null)" = "$owner" ]; then
          for claim in "$DATA_DIR"/lock-claim."$owner".*; do
            [ ! "$claim" -ef "$APPLY_LOCK_DIR/owner" ] || rm -f "$claim"
          done
          rm -rf "$APPLY_LOCK_DIR"
        else
          rmdir "$APPLY_LOCK_DIR/reaper" 2>/dev/null || true
        fi
      fi
    fi
    attempt=$((attempt + 1))
    [ "$attempt" -gt "$max_wait" ] || sleep 1
  done
  rm -f "$token"
  log_event lock lifecycle all "$attempt" 1 busy "$owner_type"
  return 1
}

release_apply_lock() {
  if [ -n "${HYPERGPM_LOCK_TOKEN:-}" ] && [ "$HYPERGPM_LOCK_TOKEN" -ef "$APPLY_LOCK_DIR/owner" ]; then
    rm -rf "$APPLY_LOCK_DIR"
    rm -f "$HYPERGPM_LOCK_TOKEN"
  fi
  HYPERGPM_LOCK_TOKEN=''
}

recover_user_transaction() {
  local user="$1" journal="$STATE_DIR/user_${1}.txn" key before target actual rc=0
  [ -f "$journal" ] || return 0
  local transaction_id
  transaction_id=$(plan_value "$journal" transaction_id)
  if [ -n "$transaction_id" ] && [ "$transaction_id" = "$(plan_value "$STATE_DIR/user_${user}.last" transaction_id)" ]; then
    rm -f "$journal" || return 1
    return 0
  fi
  [ "$(user_state "$user")" = unlocked ] || return 1
  for key in autofill_service credential_service_primary credential_service; do
    before=$(plan_value "$journal" "${key}_before") || continue
    target=$(plan_value "$journal" "${key}_target") || { rc=1; continue; }
    actual=$(settings_get "$user" "$key") || { rc=1; continue; }
    if [ "$actual" = "$target" ]; then
      restore_key_value "$user" "$key" "$before" "$target" || rc=1
    fi
  done
  if [ "$rc" -eq 0 ]; then rm -f "$journal" || rc=1; fi
  return "$rc"
}

journal_key() {
  local user="$1" key="$2" before="$3" target="$4" tmp file="$STATE_DIR/user_${1}.txn"
  tmp=$(mktemp "$STATE_DIR/journal.XXXXXX") || return 1
  if [ -f "$file" ]; then cat "$file" > "$tmp"
  else printf 'transaction_id=%s\n' "${tmp##*/}" > "$tmp"; fi \
    && printf '%s_before=%s\n%s_target=%s\n' "$key" "$before" "$key" "$target" >> "$tmp" \
    && mv "$tmp" "$file" && return 0
  rm -f "$tmp"
  return 1
}

apply_google_route_for_user() {
  local user="$1" mode="$2" plan="$3" action key before target rc=0 managed tmp old actual write_rc
  local credential_managed=0 primary_managed=0 autofill_managed=0 credential='' primary='' autofill='' completed=0
  local journal="$STATE_DIR/user_${1}.txn"
  user_result=failed user_reason=planning_failed
  if [ -f "$journal" ] && ! recover_user_transaction "$user"; then
    if [ "$(user_state "$user")" = locked ]; then
      user_result=deferred user_reason=user_locked
      return 0
    fi
    user_reason=recovery_failed
    return 1
  fi
  plan_google_route_for_user "$user" "$mode" "$plan" "$route_feature" "$route_reason" "$route_failure" || return 1
  [ "${HYPERGPM_EXPLAIN:-0}" != 1 ] || print_route_plan_file "$plan" >&2
  action=$(plan_value "$plan" action) || return 1
  user_reason=$(plan_value "$plan" reason) || return 1
  if [ "$action" != apply ]; then
    log_event route_plan secure "$user" 1 0 "$action" "$user_reason"
    [ "$action" != blocked ] || return 1
    case "$user_reason" in
      user_locked) user_result=deferred ;;
      *) user_result=skipped ;;
    esac
    return 0
  fi
  [ "$(plan_value "$plan" cacheable)" = 1 ] || cacheable=0
  user_reason=backup_failed
  backup_settings_once "$user" "$plan" || return 1
  old="$STATE_DIR/user_${user}.last"
  user_reason=settings_write_failed
  for key in credential_service credential_service_primary autofill_service; do
    before=$(plan_value "$plan" "current_$key") || break
    if [ "$key" = autofill_service ]; then
      action=$(plan_value "$plan" autofill_action) || break
      target=$(plan_value "$plan" gms_autofill_provider) || break
    else
      action=$(plan_value "$plan" "${key}_action") || break
      target=$(plan_value "$plan" "target_$key") || break
    fi
    managed=0
    if [ -f "$old" ] && ownership_key_managed "$old" "$key"; then
      # A transient read failure cannot relinquish ownership of an older write.
      if [ "$action" = unsupported ]; then
        before=$(plan_value "$old" "$key") || break
        managed=1
      elif [ "$before" = "$(plan_value "$old" "$key")" ]; then managed=1; fi
    fi
    if [ "$action" = set ] && [ "$before" != "$target" ]; then
      if settings_put "$user" "$key" "$target" "$before" journal; then
        before=$target
        managed=1
      else
        write_rc=$?
        rc=1
        if [ "$write_rc" -eq 2 ]; then
          user_reason=selection_changed_during_apply
          managed=0
        fi
        if [ "$key" != autofill_service ] && [ "$mode" != force ]; then break; fi
        # Force permits partial support. Autofill is independent in both modes.
        # Retire only the failed key after restoring any in-flight write.
        if [ -f "$journal" ] && plan_value "$journal" "${key}_before" >/dev/null; then
          actual=$(settings_get "$user" "$key") || break
          if [ "$actual" = "$target" ]; then
            restore_key_value "$user" "$key" "$before" "$target" || break
          elif [ "$actual" != "${before:-null}" ]; then
            before=$actual
            managed=0
          fi
          tmp=$(mktemp "$STATE_DIR/journal.XXXXXX") || break
          awk -v key="$key" 'index($0,key "_before=") != 1 && index($0,key "_target=") != 1' \
            "$journal" > "$tmp" || break
          mv "$tmp" "$journal" || break
        fi
      fi
    fi
    case "$key" in
      credential_service) credential_managed=$managed; credential=$before ;;
      credential_service_primary) primary_managed=$managed; primary=$before ;;
      autofill_service) autofill_managed=$managed; autofill=$before ;;
    esac
    completed=$((completed + 1))
  done
  if [ "$completed" -eq 3 ] && record_route_ownership "$user" "$credential_managed" "$credential" \
    "$primary_managed" "$primary" "$autofill_managed" "$autofill" "$mode"; then
    rm -f "$journal" || rc=1
  else
    recover_user_transaction "$user" || true
    rc=1
  fi
  if [ "$rc" -eq 0 ]; then user_result=applied; user_reason=none; fi
  log_event route_apply secure "$user" 1 "$rc" "$user_result" "$mode:$user_reason"
  return "$rc"
}

apply_google_route_locked() {
  local users="$1" subset="${2:-}" user rc=0 user_result user_reason cacheable=1 plan
  local applied=0 skipped=0 deferred='' retry='' route_failure drift=0 permanent=0
  [ -z "$subset" ] || cacheable=0
  route_failure=$(failure_evidence_for_route)
  plan=$(mktemp "${HYPERGPM_TIMEOUT_DIR:-$DATA_DIR}/plan.XXXXXX") || return 1
  for user in $users; do
    if [ -n "$subset" ]; then case " $subset " in *" $user "*) ;; *) continue ;; esac; fi
    apply_google_route_for_user "$user" "$route_mode" "$plan" || rc=1
    case "$user_result" in
      applied) applied=$((applied + 1)) ;;
      deferred) deferred="$deferred${deferred:+ }$user" ;;
      skipped)
        skipped=$((skipped + 1))
        case "$user_reason" in selection_changed_since_last_apply|owned_setting_unreadable) drift=1 ;; esac ;;
      failed) case "$user_reason" in
        provider_missing_or_invalid|gms_missing) retry="$retry${retry:+ }$user" ;;
        *) permanent=1 ;;
      esac ;;
    esac
  done
  rm -f "$plan"
  HYPERGPM_RETRY_USERS=$retry
  HYPERGPM_NONRETRY_FAILURE=$permanent
  HYPERGPM_DEFERRED_USERS=$deferred
  if [ "$rc" -ne 0 ]; then HYPERGPM_ROUTE_RESULT=failed
  elif [ "$applied" -gt 0 ]; then
    if [ "$skipped" -gt 0 ] || [ -n "$deferred" ]; then HYPERGPM_ROUTE_RESULT=mixed
    else HYPERGPM_ROUTE_RESULT=applied; fi
  elif [ -n "$deferred" ]; then HYPERGPM_ROUTE_RESULT=deferred
  else HYPERGPM_ROUTE_RESULT=skipped; fi
  if [ "$drift" = 1 ]; then
    printf 'state=detected\nreason=owned_route_changed_or_unreadable\n' > "$STATE_DIR/ownership-conflict"
    set_quick_check_result drift owned_route_changed_or_unreadable
  elif [ "$HYPERGPM_ROUTE_RESULT" = applied ] && [ -z "$subset" ]; then
    rm -f "$STATE_DIR/ownership-conflict"
    [ ! -f "$STATE_DIR/last-failure-class" ] || write_failure_class none
  fi
  if [ "$HYPERGPM_ROUTE_RESULT" = applied ] && [ "$cacheable" = 1 ]; then
    save_route_fingerprint "$route_mode" "$users" || rc=1
  else
    rm -f "$FINGERPRINT_FILE"
  fi
  return "$rc"
}

apply_google_route_under_lock() {
  local explicit="$1" subset="${2:-}" level now scanned boot previous users rc
  local route_api route_os route_incremental route_display route_stability route_profile route_feature route_auto route_mode route_reason
  HYPERGPM_ROUTE_RESULT=failed HYPERGPM_RETRY_USERS='' HYPERGPM_DEFERRED_USERS='' HYPERGPM_NONRETRY_FAILURE=0
  if [ -f "$STATE_DIR/restore-paused" ] && [ -z "$explicit" ]; then
    set_quick_check_result paused restored_by_user
    HYPERGPM_ROUTE_RESULT=paused
    return 0
  fi
  load_platform
  now=$(epoch_seconds)
  scanned=$(cached_conflict_value scanned_at)
  boot=$(current_boot_id)
  previous=$(cached_conflict_value boot_id)
  case "$scanned" in ''|*[!0-9]*) scanned=0 ;; esac
  level=''
  if [ "${HYPERGPM_REFRESH_CONFLICT:-0}" = 1 ] || [ -n "$explicit" ] \
    || [ "$previous" != "$boot" ] || [ "$now" -lt "$scanned" ] || [ $((now - scanned)) -ge 60 ] \
    || [ "$(cached_conflict_value modules_identity)" != "$(modules_identity)" ]; then
    level=$(scan_module_conflicts decision 2>/dev/null) || level=unknown
  fi
  [ -n "$level" ] || level=$(conflict_level)
  resolve_route_mode "$explicit" "$level" || return 2
  if [ "$route_mode" = observe-only ]; then
    HYPERGPM_ROUTE_RESULT=observed
    [ ! -f "$FINGERPRINT_FILE" ] || rm -f "$FINGERPRINT_FILE"
    set_quick_check_result observed "$route_reason"
    log_event route_apply policy all 1 0 observed "$route_reason"
    [ "${HYPERGPM_EXPLAIN:-0}" != 1 ] || echo "action=observe reason=$route_reason" >&2
    return 0
  fi
  if [ "$route_feature" = false ]; then
    set_quick_check_result blocked credential_feature_unavailable
    rm -f "$FINGERPRINT_FILE"
    return 1
  fi
  users=$(list_users) || return 1
  if [ -z "$subset" ] && [ "$level" = none ] && quick_route_check "$route_mode" "$users"; then
    HYPERGPM_ROUTE_RESULT=stable
    [ -z "$explicit" ] || rm -f "$STATE_DIR/restore-paused"
    return 0
  fi
  # Per-user planning checks prior ownership even if a separate change
  # (for example a GMS update) invalidated the fingerprint.
  apply_google_route_locked "$users" "$subset"
  rc=$?
  if [ "$rc" -eq 0 ] && [ -n "$explicit" ] && [ "$HYPERGPM_ROUTE_RESULT" = applied ]; then
    rm -f "$STATE_DIR/restore-paused" || return 1
  fi
  return "$rc"
}

apply_google_route() {
  local explicit="${1:-}" rc
  HYPERGPM_ROUTE_RESULT=failed
  case "$explicit" in ''|observe-only|conservative|force) ;; *) return 2 ;; esac
  acquire_apply_lock "${HYPERGPM_LOCK_OWNER:-manual}" || return 1
  apply_google_route_under_lock "$explicit"
  rc=$?
  release_apply_lock
  return "$rc"
}

current_boot_id() {
  local value
  value=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '\r\n')
  [ -n "$value" ] || value=$(getprop_safe ro.runtime.firstboot)
  [ -n "$value" ] || value=unknown
  echo "$value"
}

apply_google_route_once_per_boot() {
  local source="${1:-boot}" marker_file="$STATE_DIR/boot-apply" boot_id previous rc attempt=1 retry deferred permanent
  local HYPERGPM_BOOT_PATH=1 HYPERGPM_ALLOW_PACKAGE_DUMP=0 HYPERGPM_LOCK_OWNER="$source"
  HYPERGPM_ROUTE_RESULT=duplicate HYPERGPM_DEFERRED_USERS=''
  boot_id=$(current_boot_id)
  previous=$(plan_value "$marker_file" boot_id 2>/dev/null || true)
  if [ "$boot_id" != unknown ] && [ "$previous" = "$boot_id" ]; then return 0; fi
  acquire_apply_lock "$source" 5 || return 1
  previous=$(plan_value "$marker_file" boot_id 2>/dev/null || true)
  if [ "$boot_id" != unknown ] && [ "$previous" = "$boot_id" ]; then
    release_apply_lock
    return 0
  fi
  apply_google_route_under_lock ''
  rc=$?
  if [ "$rc" -ne 0 ] && [ -n "$HYPERGPM_RETRY_USERS" ]; then
    retry=$HYPERGPM_RETRY_USERS deferred=$HYPERGPM_DEFERRED_USERS permanent=$HYPERGPM_NONRETRY_FAILURE
    sleep 5
    attempt=2
    apply_google_route_under_lock '' "$retry"
    rc=$?
    HYPERGPM_DEFERRED_USERS="${deferred}${deferred:+ }$HYPERGPM_DEFERRED_USERS"
    HYPERGPM_DEFERRED_USERS=${HYPERGPM_DEFERRED_USERS% }
    if [ "$permanent" = 1 ]; then rc=1; HYPERGPM_ROUTE_RESULT=failed
    elif [ "$rc" = 0 ] && [ -n "$deferred" ]; then HYPERGPM_ROUTE_RESULT=mixed; fi
  fi
  printf '%s\n' "boot_id=$boot_id" "source=$source" "route=$HYPERGPM_ROUTE_RESULT" "result=$rc" \
    "attempts=$attempt" "finished_at=$(epoch_seconds)" > "$marker_file.tmp.$$" 2>/dev/null \
    && mv "$marker_file.tmp.$$" "$marker_file" 2>/dev/null || true
  release_apply_lock
  log_event boot_apply lifecycle all "$attempt" "$rc" "$HYPERGPM_ROUTE_RESULT" "$source"
  return "$rc"
}

classify_failure_text() {
  local text="$1"
  if printf '%s\n' "$text" | grep -Eiq \
    'Remote entry being dropped as it is not from the service configured by the OEM|Remote entry being dropped as it does not meet the restriction checks'; then
    echo deep_oem_hybrid_restriction
  elif printf '%s\n' "$text" | grep -Eiq 'TYPE_NO_CREATE_OPTIONS|NoCreateOptionException'; then
    echo no_create_options
  elif output_has_transaction_error "$text"; then
    echo settings_binder_transient
  else
    echo none
  fi
}

classify_recent_failure() {
  local raw output rc
  raw=$(run_with_timeout 3 logcat -d -t 500 2>/dev/null)
  rc=$?
  [ "$rc" -eq 0 ] || { echo unknown; return; }
  output=$(printf '%s\n' "$raw" \
    | grep -Ei 'Remote entry being dropped|TYPE_NO_CREATE_OPTIONS|NoCreateOptionException|Failed transaction' \
    | tail -n 80)
  classify_failure_text "$output"
}

verify_owned_routes() {
  local user state_file key expected actual rc=0 users checked=0
  users=$(list_users) || return 1
  for user in $users; do
    state_file="$STATE_DIR/user_${user}.last"
    [ -f "$state_file" ] || continue
    [ "$(user_state "$user")" = unlocked ] || continue
    for key in credential_service credential_service_primary autofill_service; do
      ownership_key_managed "$state_file" "$key" || continue
      expected=$(plan_value "$state_file" "$key") || { rc=1; continue; }
      actual=$(settings_get "$user" "$key") || { rc=1; continue; }
      checked=1
      if [ "$actual" != "$expected" ]; then
        log_event route_verify secure "$user" 1 1 settings_rewritten_by_oem "$key"
        write_failure_class settings_rewritten_by_oem 2>/dev/null || true
        rc=1
      fi
    done
  done
  if [ "$rc" = 0 ] && [ "$checked" = 1 ] && [ "$(stored_failure_class)" = settings_rewritten_by_oem ]; then
    write_failure_class none 2>/dev/null || true
  fi
  return "$rc"
}

verify_owned_routes_once() {
  local source="${1:-boot}" marker_file="$STATE_DIR/boot-verify" boot_id previous rc
  boot_id=$(current_boot_id)
  previous=$(plan_value "$marker_file" boot_id 2>/dev/null || true)
  [ "$boot_id" = unknown ] || [ "$previous" != "$boot_id" ] || return 0
  verify_owned_routes
  rc=$?
  printf 'boot_id=%s\nsource=%s\nresult=%s\n' "$boot_id" "$source" "$rc" > "$marker_file"
  return "$rc"
}

route_kind() {
  case "$1" in
    '<read failed>') echo unknown ;;
    ''|null) echo empty ;;
    "$GMS_PKG"/*) echo google ;;
    *) if is_oem_provider "${1%%:*}"; then echo oem; else echo other; fi ;;
  esac
}

# The public path emits enums and counts only. No raw settings, device
# properties, package names, profile IDs, user IDs or arbitrary tool output.
user_status() {
  local user="$1" format="$2" state secure_state key credential primary autofill providers value
  local credential_key_state=present primary_key_state=present autofill_key_state=present
  local service_state=unknown service_query=unknown service_providers='' service_autofill='' service_complete
  local failure="$status_failure" owned="$STATE_DIR/user_${user}.last" expected
  state=$(user_state "$user")
  if [ "$state" = unlocked ]; then
    load_services "$user"
    credential=$(settings_get "$user" credential_service) || { credential_key_state=unsupported; credential='<read failed>'; }
    primary=$(settings_get "$user" credential_service_primary) || { primary_key_state=unsupported; primary='<read failed>'; }
    autofill=$(settings_get "$user" autofill_service) || { autofill_key_state=unsupported; autofill='<read failed>'; }
  else
    credential_key_state=not_read primary_key_state=not_read autofill_key_state=not_read
    credential='<read failed>' primary='<read failed>' autofill='<read failed>'
  fi
  case "$credential_key_state:$primary_key_state:$autofill_key_state" in
    present:present:present) secure_state=present ;;
    *present*) secure_state=partial ;;
    *) secure_state=unknown ;;
  esac
  # A previous verification warning is device-wide. Report drift only for a
  # readable key that differs from this profile's last managed value.
  if [ "$secure_state" != unknown ] && [ -f "$owned" ]; then
    for key in credential_service credential_service_primary autofill_service; do
      case "$key" in
        credential_service) value=$credential ;;
        credential_service_primary) value=$primary ;;
        autofill_service) value=$autofill ;;
      esac
      [ "$value" != '<read failed>' ] || continue
      ownership_key_managed "$owned" "$key" || continue
      expected=$(plan_value "$owned" "$key") || continue
      if [ "$value" != "$expected" ]; then
        secure_state=rewritten
        case "$failure" in none|unknown) failure=settings_rewritten_by_oem ;; esac
        break
      fi
      [ "$secure_state" != present ] || secure_state=writable
    done
  fi
  printf '%s\n' "user_state=$state" "gms_state=$service_state" "provider_query=$service_query" \
    "secure_keys=$secure_state" "credential_service_key=$credential_key_state" \
    "credential_service_primary_key=$primary_key_state" "autofill_service_key=$autofill_key_state" \
    "credential_route=$(route_kind "$credential")" "primary_route=$(route_kind "$primary")" \
    "autofill_route=$(route_kind "$autofill")" "failure_class=$failure"
  if [ "$state" = unlocked ]; then
    echo "oem_dialog_resource=$(framework_component_resource_state "$user" config_oemCredentialManagerDialogComponent)"
    echo "hybrid_service_resource=$(framework_component_resource_state "$user" config_defaultCredentialManagerHybridService)"
    echo "credential_autofill_resource=$(framework_component_resource_state "$user" config_defaultCredentialManagerAutofillService)"
    echo "default_provider_resource=$(framework_provider_array_state "$user" config_enabledCredentialProviderService)"
    echo "primary_provider_resource=$(framework_provider_array_state "$user" config_primaryCredentialProviderService)"
  fi
  [ "$format" != public ] || return 0
  providers=$(build_gms_provider_list "$service_providers")
  echo "gms_credential_provider=${providers%%:*}"
  echo "gms_autofill_provider=$service_autofill"
  [ "$state" = unlocked ] || return 0
  echo "=== User $user routing ==="
  echo "discovered GMS providers:"
  printf '%s\n' "$service_providers" | sed '/^$/d; s/^/  /'
  echo "chosen provider list: $providers"
  echo "chosen GMS autofill: $service_autofill"
  echo "Xiaomi providers found:"
  discover_xiaomi_credential_providers "$user" | sed 's/^/  /'
  printf '%s\n' "credential_service=$credential" "credential_service_primary=$primary" "autofill_service=$autofill"
}

show_status() {
  local format="${1:-full}" users="${2:-}" user level index=0 status_failure status_stored_failure
  local route_api route_os route_incremental route_display route_stability route_profile route_feature route_auto route_mode route_reason
  [ -n "$users" ] || users=$(list_users) || { echo 'Android user list unavailable' >&2; return 1; }
  load_platform
  level=$(conflict_level)
  resolve_route_mode '' "$level" || return 1
  if [ "$#" -ge 3 ]; then status_failure=$3; else status_failure=$(classify_recent_failure); fi
  case "$status_failure" in
    none|unknown)
      status_stored_failure=$(stored_failure_class)
      case "$status_stored_failure" in none|settings_rewritten_by_oem) ;; *) status_failure=$status_stored_failure ;; esac ;;
  esac
  if [ "$format" != public ]; then
    echo "=== Device ==="
    echo "brand=$(getprop_safe ro.product.brand)"
    echo "model=$(getprop_safe ro.product.model)"
    echo "device=$(getprop_safe ro.product.device)"
    echo "security_patch=$(getprop_safe ro.build.version.security_patch)"
    echo "region=$(device_region)"
    echo "profile=$(platform_profile_id "$route_profile")"
    echo "quick_check=$(plan_value "$QUICK_CHECK_FILE" result 2>/dev/null || echo unavailable)"
    echo "quick_check_reason=$(quick_check_reason)"
    echo "conflict_scan=$(cached_conflict_value scan_status)"
    echo "conflict_settings_writers=$(cached_conflict_value settings_writers)"
    echo "conflict_gms_managers=$(cached_conflict_value gms_managers)"
    echo "conflict_deep_hooks=$(cached_conflict_value deep_hooks)"
    echo "conflict_framework_overlays=$(cached_conflict_value framework_overlays)"
  fi
  printf '%s\n' "platform_api=$route_api" "hyperos_major=$route_os" "build_stability=$route_stability" \
    "profile_status=$(platform_profile_status "$route_profile")" "credential_feature=$route_feature" \
    "compat_mode=$route_mode" "compat_reason=${route_reason:-capability_gated_settings_route}" "conflict_level=$level"
  case "$status_failure" in
    deep_oem_hybrid_restriction) echo oem_hybrid=detected ;;
    unknown) echo oem_hybrid=unknown ;;
    *) echo oem_hybrid=not_detected ;;
  esac
  for user in $users; do
    index=$((index + 1))
    if [ "$format" = public ]; then echo "=== Profile $index ==="; else echo "=== User $user capabilities ==="; fi
    user_status "$user" "$format" || return 1
    echo ""
  done
}

report_progress() {
  [ "${HYPERGPM_REPORT_PROGRESS:-0}" = "1" ] && echo "  - $*" >&2
}

epoch_seconds() {
  date '+%s' 2>/dev/null || echo 0
}

report_seconds_left() {
  local deadline="$1" now remaining
  now=$(epoch_seconds)
  case "$deadline:$now" in
    *[!0-9:]*|0:*|*:0) echo "$REPORT_TOTAL_SECONDS"; return ;;
  esac
  remaining=$((deadline - now))
  [ "$remaining" -gt 0 ] || remaining=0
  echo "$remaining"
}

capture_report_command() {
  local destination="$1" summary="$2" section_id="$3" requested="$4" line_limit="$5" deadline="$6"
  shift 6
  capture_report_filtered "$destination" "$summary" "$section_id" "$requested" '' "$line_limit" "$deadline" "$@"
}

capture_report_filtered() {
  local destination="$1" summary="$2" section_id="$3" requested="$4" pattern="$5" line_limit="$6" deadline="$7"
  shift 7
  local temporary_file status remaining seconds start finish elapsed section_status
  temporary_file="$destination.$section_id.$$.tmp"
  remaining=$(report_seconds_left "$deadline")
  if [ "$remaining" -le 0 ]; then
    echo "[skipped: report total budget exhausted]" >> "$destination"
    echo "section=$section_id status=skipped elapsed=0s" >> "$summary"
    return 0
  fi
  seconds="$requested"
  [ "$remaining" -lt "$seconds" ] && seconds="$remaining"
  start=$(epoch_seconds)
  run_with_timeout "$seconds" "$@" > "$temporary_file" 2>/dev/null
  status=$?
  if [ "$section_id" = logcat ]; then
    if [ "$status" -eq 0 ]; then
      failure=$(classify_failure_text "$(grep -Ei "$pattern" "$temporary_file" | tail -n "$line_limit")")
    else failure=unknown; fi
  fi
  if [ "$report_mode" = public ] && [ "$section_id" != status ]; then
    # Never copy raw dumps, logcat messages or command errors into a public report.
    printf '%s_matching_lines=%s\n' "$section_id" "$(grep -Eic "$pattern" "$temporary_file" || true)" >> "$destination"
  elif [ -n "$pattern" ]; then
    grep -Ei "$pattern" "$temporary_file" | head -n "$line_limit" >> "$destination" 2>/dev/null || true
  else
    head -n "$line_limit" "$temporary_file" >> "$destination" 2>/dev/null || true
  fi
  case "$status" in
    0) section_status=ok ;;
    124|137|143)
      section_status=timeout
      echo "[timed out after ${seconds}s]" >> "$destination"
      ;;
    *)
      section_status=failed
      echo "[command exited with status $status]" >> "$destination"
      ;;
  esac
  finish=$(epoch_seconds)
  elapsed=$((finish - start))
  [ "$elapsed" -ge 0 ] 2>/dev/null || elapsed=0
  echo "section=$section_id status=$section_status elapsed=${elapsed}s" >> "$summary"
  rm -f "$temporary_file" 2>/dev/null || true
}

sanitize_report() {
  local source="$1" destination="$2" intermediate rc
  intermediate="$source.redacted.$$"
  awk '
    {
      lower=tolower($0)
      if (lower ~ /(android[_ ]?id|imei|meid|subscriber[_ ]?id|phone[_ ]?number|ssid|bssid|wifi[_ ]?mac|serial[_ ]?number|password|access[_ ]?token|refresh[_ ]?token|api[_ ]?key|authorization|cookie|secret)[[:space:]]*[=:]/) {
        print "[redacted sensitive field]"
      } else {
        print
      }
    }
  ' "$source" > "$intermediate" 2>/dev/null || return 1
  sed -E \
    -e 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/[REDACTED_EMAIL]/g' \
    -e 's/([0-9]{1,3}\.){3}[0-9]{1,3}/[REDACTED_IP]/g' \
    -e 's/([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}/[REDACTED_MAC]/g' \
    -e 's#/(Users|home)/[^ /]+/#[REDACTED_HOST_PATH]/#g' \
    -e 's/(Bearer|Basic)[[:space:]]+[A-Za-z0-9._~+\/-]+/\1 [REDACTED_TOKEN]/g' \
    -e 's/(gh[pousr]_[A-Za-z0-9_]+|github_pat_[A-Za-z0-9_]+)/[REDACTED_TOKEN]/g' \
    "$intermediate" > "$destination" 2>/dev/null
  rc=$?
  rm -f "$intermediate" 2>/dev/null || true
  return "$rc"
}

# Keep the just-published report plus four newest older reports. Do not
# parse ls output or split file names containing spaces or line breaks.
prune_reports() {
  local file a='' b='' c='' d='' displaced
  for file in "$LOG_DIR"/report-*.txt; do
    [ -f "$file" ] && [ "$file" != "$1" ] || continue
    displaced=$d
    if [ -z "$a" ] || [ "$file" -nt "$a" ]; then d=$c; c=$b; b=$a; a=$file
    elif [ -z "$b" ] || [ "$file" -nt "$b" ]; then d=$c; c=$b; b=$file
    elif [ -z "$c" ] || [ "$file" -nt "$c" ]; then d=$c; c=$file
    elif [ -z "$d" ] || [ "$file" -nt "$d" ]; then d=$file
    else displaced=$file; fi
    [ -z "$displaced" ] || rm -f "$displaced" 2>/dev/null || true
  done
}

collect_report() (
  local report_mode="${1:-public}" report_file raw_file summary_file timestamp config_dir config_index
  local started deadline failure=unknown work
  case "$report_mode" in public|private) ;; *) echo 'invalid report mode' >&2; return 2 ;; esac
  timestamp=$(date '+%Y%m%d-%H%M%S' 2>/dev/null || echo now)
  work=$(mktemp -d "${HYPERGPM_TIMEOUT_DIR:-$DATA_DIR}/report.XXXXXX") || return 1
  trap 'rm -rf "$work"' EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
  raw_file="$work/raw"
  summary_file="$work/summary"
  report_file="$LOG_DIR/report-$report_mode-$timestamp-${work##*.}.txt"
  : > "$summary_file" || return 1
  started=$(epoch_seconds)
  deadline=$((started + REPORT_TOTAL_SECONDS))

  {
    echo "HyperGPM Router report $timestamp mode=$report_mode"
    echo ""
  } >> "$raw_file"

  report_progress "bounded module conflict scan"
  {
    echo "=== Module conflict summary ==="
    scan_module_conflicts "$report_mode" 2>/dev/null || echo "scan_status=failed"
    echo ""
  } >> "$raw_file"

  report_progress "recent credential logcat"
  echo "=== Recent Credential logcat ===" >> "$raw_file"
  capture_report_filtered "$raw_file" "$summary_file" logcat "$REPORT_TIMEOUT_SECONDS" \
    'Credential|CredMan|CreateCredential|TYPE_NO_CREATE_OPTIONS|Remote entry|Provider|HyperPasskey|FIDO|passkey|Failed transaction' \
    220 "$deadline" logcat -d -t 1200

  report_progress "providers and secure settings"
  capture_report_command "$raw_file" "$summary_file" status 12 260 "$deadline" show_status "$report_mode" '' "$failure"

  report_progress "Credential Manager state"
  {
    echo "=== dumpsys credential ==="
  } >> "$raw_file" 2>&1
  capture_report_filtered "$raw_file" "$summary_file" credential "$REPORT_TIMEOUT_SECONDS" \
    'Credential|Provider|Create|Remote|TYPE_NO_CREATE_OPTIONS|service' 180 "$deadline" dumpsys credential

  if [ "$report_mode" = "private" ]; then
    report_progress "bounded system configuration scan"
    echo "" >> "$raw_file"
    echo "=== Credential-related system configuration files ===" >> "$raw_file"
    config_index=0
    for config_dir in \
      /system/etc/permissions /system/etc/sysconfig \
      /system_ext/etc/permissions /system_ext/etc/sysconfig \
      /product/etc/permissions /product/etc/sysconfig \
      /vendor/etc/permissions /vendor/etc/sysconfig \
      /odm/etc/permissions /odm/etc/sysconfig; do
      [ -d "$config_dir" ] || continue
      config_index=$((config_index + 1))
      echo "-- $config_dir --" >> "$raw_file"
      capture_report_command "$raw_file" "$summary_file" "config-$config_index" 1 30 "$deadline" \
        grep -RIlE 'credential_service|CredentialProviderService|passkey|fido|autofill_service' "$config_dir"
    done

    report_progress "package summaries"
    echo "" >> "$raw_file"
    echo "=== Package snippets: com.android.settings ===" >> "$raw_file"
    capture_report_filtered "$raw_file" "$summary_file" settings-package "$REPORT_TIMEOUT_SECONDS" \
      'credentials|credential|autofill|passkey|default' 120 "$deadline" dumpsys package com.android.settings
    echo "" >> "$raw_file"
    echo "=== Package snippets: com.miui.securitycenter ===" >> "$raw_file"
    capture_report_filtered "$raw_file" "$summary_file" securitycenter-package "$REPORT_TIMEOUT_SECONDS" \
      'credential|autofill|passkey|fido|settings' 120 "$deadline" dumpsys package com.miui.securitycenter
    echo "" >> "$raw_file"
    echo "=== Package snippets: com.google.android.gms ===" >> "$raw_file"
    capture_report_filtered "$raw_file" "$summary_file" gms-package "$REPORT_TIMEOUT_SECONDS" \
      'CredentialProviderService|PasswordAndPasskeyService|credman|identitycredentials|CredentialChooser|autofill|RemoteService' \
      160 "$deadline" dumpsys package "$GMS_PKG"
  fi

  if [ "$report_mode" = "private" ]; then
    report_progress "module operation log"
    echo "" >> "$raw_file"
    echo "=== HyperGPM Router log ===" >> "$raw_file"
    if [ -f "$(log_file)" ]; then
      tail -n 160 "$(log_file)" >> "$raw_file" 2>&1 || true
    else
      echo "[router log not found]" >> "$raw_file"
    fi
  fi

  {
    echo ""
    echo "=== Collection summary ==="
    cat "$summary_file"
    echo "failure_class=$failure"
    echo "total_budget=${REPORT_TOTAL_SECONDS}s"
  } >> "$raw_file"

  sanitize_report "$raw_file" "$work/ready" && [ -s "$work/ready" ] \
    && mv "$work/ready" "$report_file" || return 1
  prune_reports "$report_file"
  echo "$report_file"
)

start_activity() {
  local out
  out=$(run_with_timeout 3 am start "$@" 2>&1) || return "$?"
  case "$out" in
    *Error:*|*Exception*|*"Permission Denial"*|*"Failure calling service"*) return 1 ;;
  esac
  return 0
}

open_settings_pages() {
  local settings_result=failed page_result=failed rc result
  local url='https://myaccount.google.com/signinoptions/passkeys'
  # AOSP's provider picker matches a package: URI. Some vendor versions
  # only register the bare action. Do not relaunch a timed-out intent.
  if start_activity -a android.settings.CREDENTIAL_PROVIDER -d "package:$GMS_PKG" \
    || { [ "$?" != 124 ] && start_activity -a android.settings.CREDENTIAL_PROVIDER; }; then
    settings_result=ok
    sleep 1
  fi
  if start_activity -a android.intent.action.VIEW -d "$url" -p "$CHROME_PKG" \
    || { [ "$?" != 124 ] && start_activity -a android.intent.action.VIEW -d "$url"; }; then
    page_result=ok
  fi
  echo "credential_settings=$settings_result google_passkeys=$page_result"
  case "$settings_result:$page_result" in
    ok:ok) rc=0 result=ok ;;
    failed:failed) rc=1 result=failed ;;
    *) rc=2 result=partial ;;
  esac
  log_event open activity all 1 "$rc" "$result" "credential_settings=$settings_result,google_passkeys=$page_result"
  return "$rc"
}

# Entry-level budget includes discovery, backoff and a delayed read-only check.
boot_cycle() {
  local source="${1:-boot}" HYPERGPM_BOOT_PATH=1 HYPERGPM_ALLOW_PACKAGE_DUMP=0
  local HYPERGPM_ROUTE_RESULT HYPERGPM_RETRY_USERS HYPERGPM_DEFERRED_USERS deferred
  apply_google_route_once_per_boot "$source" || true
  case "$HYPERGPM_ROUTE_RESULT" in duplicate|observed|paused|skipped) return 0 ;; esac
  deferred=$HYPERGPM_DEFERRED_USERS
  # No idle timer when there is neither an owned route nor a locked user.
  if [ -z "$deferred" ]; then
    set -- "$STATE_DIR"/user_*.last
    [ -f "$1" ] && grep -q '_managed=1$' "$@" 2>/dev/null || return 0
  fi
  sleep 15
  [ ! -f "$STATE_DIR/restore-paused" ] || return 0
  if [ -n "$deferred" ] && acquire_apply_lock "$source" 3; then
    apply_google_route_under_lock '' "$deferred" || true
    release_apply_lock
  fi
  verify_owned_routes_once "$source"
}
