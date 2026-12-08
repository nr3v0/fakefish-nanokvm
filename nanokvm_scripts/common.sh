#!/bin/bash
# Shared helper for the FakeFish NanoKVM provider.
# FakeFish exports BMC_ENDPOINT (--remote-bmc: the NanoKVM address) and BMC_USERNAME /
# BMC_PASSWORD (the caller's Basic Auth), which the NanoKVM itself checks at login.
set -o pipefail
: "${BMC_ENDPOINT:?BMC_ENDPOINT not set}" "${BMC_USERNAME:?BMC_USERNAME not set}"
# The SSH settings are the shared library's FF_SSH_*; the older KVM_SSH_* names are still read.
FF_SSH_KEY="${FF_SSH_KEY:-${KVM_SSH_KEY:-}}"; FF_SSH_BIN="${FF_SSH_BIN:-${KVM_SSH_BIN:-}}"; FF_SSH_USER="${FF_SSH_USER:-${KVM_SSH_USER:-}}"
. "${FAKEFISH_LIB:-/opt/fakefish/lib/fakefish-lib.sh}"

# NanoKVM serves plain HTTP unless HTTPS was turned on in its settings; then it redirects every
# HTTP request. An address without a scheme starts as HTTP; when the device redirects to HTTPS
# the provider follows, and remembers it for this device (nano_follow_https). Give https://...
# to start there.
NANO_HTTPS_FILE="$FAKEFISH_LOCK_DIR/nanokvm-https-$(printf '%s' "$BMC_ENDPOINT" | tr -c 'A-Za-z0-9._-' '_')"
case "$BMC_ENDPOINT" in
  *://*) NANO_BASE="${BMC_ENDPOINT%/}" ;;
  *)     if [ -f "$NANO_HTTPS_FILE" ]; then NANO_BASE="https://$BMC_ENDPOINT"; else NANO_BASE="http://$BMC_ENDPOINT"; fi ;;
esac
# Called when a reply was a redirect: true if the provider switched to HTTPS and the call should be repeated.
nano_follow_https() {
  case "$NANO_BASE" in http://*) ;; *) return 1 ;; esac
  NANO_BASE="https://${NANO_BASE#http://}"
  : > "$NANO_HTTPS_FILE" 2>/dev/null
  log_info "$BMC_ENDPOINT redirects to HTTPS: using $NANO_BASE from now on"
}
NANO_TIMEOUT="${NANOKVM_TIMEOUT:-30}"

# The session token is cached per (device, user, password), so polling PowerState does not log
# in every time, and a caller with a different password never reuses somebody else's session.
_fp=$(printf '%s\0%s\0%s' "$BMC_ENDPOINT" "$BMC_USERNAME" "${BMC_PASSWORD:-}" | sha256sum | cut -c1-32)
NANO_TOKEN_FILE="$FAKEFISH_STATE_DIR/nanokvm-token-$_fp"
NANO_DENY_FILE="$FAKEFISH_STATE_DIR/nanokvm-denied-$_fp"

# The web UI sends the password AES-256-CBC encrypted in OpenSSL "Salted__" format (MD5 key
# derivation) with this fixed, public passphrase, base64 and then URL-encoded.
NANO_PASSPHRASE=nanokvm-sipeed-2024

nano_login() {
  # A NanoKVM locks the account after repeated failed logins. Once a login was rejected, do
  # not try the same credentials again for a while: Redfish clients retry relentlessly.
  if [ -f "$NANO_DENY_FILE" ] && (( $(date +%s) - $(stat -c %Y "$NANO_DENY_FILE") < ${NANOKVM_DENY_SECONDS:-120} )); then
    log_error "these credentials were rejected by $BMC_ENDPOINT a moment ago; not retrying yet (protects against account lockout)"
    return 3
  fi
  local enc body reply code token hdr status
  enc=$(printf '%s' "${BMC_PASSWORD:-}" | openssl enc -aes-256-cbc -md md5 -salt -pass "pass:$NANO_PASSPHRASE" -base64 -A 2>/dev/null) \
    || { log_error "could not encrypt the password (is openssl installed?)"; return 1; }
  body=$(jq -cn --arg u "$BMC_USERNAME" --arg p "$enc" '{username: $u, password: ($p | @uri)}')
  hdr=$(mktemp)
  ff_tls "$NANO_BASE" || { rm -f "$hdr"; return 1; }
  reply=$(printf '%s' "$body" | ff_curl -sS --max-time "$NANO_TIMEOUT" -D "$hdr" -H 'Content-Type: application/json' --data @- "$NANO_BASE/api/auth/login") \
    || { rm -f "$hdr"; log_error "cannot reach $BMC_ENDPOINT"; return 1; }
  status=$(head -1 "$hdr" | awk '{print $2}')
  case "$status" in 30[1278]) rm -f "$hdr"; nano_follow_https && { nano_login; return $?; }
                              log_error "unexpected redirect from $BMC_ENDPOINT"; return 1 ;; esac
  # Only a JSON reply with a code is an answer about the login; anything else is not a rejection.
  code=$(jq -r '.code // "none"' <<<"$reply" 2>/dev/null); [ -n "$code" ] || code=none
  if [ "$code" != 0 ]; then
    rm -f "$hdr"
    case "$code" in
      -4|-5) log_error "the NanoKVM account is locked after failed logins" ;;
      none)  log_error "unexpected login reply from $BMC_ENDPOINT"; return 1 ;;
      *)     log_error "login rejected by $BMC_ENDPOINT" ;;
    esac
    : > "$NANO_DENY_FILE"
    return 3
  fi
  token=$(tr -d '\r' <"$hdr" | sed -n 's/^[Ss]et-[Cc]ookie: *nano-kvm-token=\([^;]*\).*/\1/p' | tail -1)
  rm -f "$hdr"
  [ -n "$token" ] || token=$(jq -r '.data.token // empty' <<<"$reply")   # older firmware
  [ -n "$token" ] || { log_error "login succeeded but no session token was returned"; return 1; }
  ( umask 177; printf '%s' "$token" > "$NANO_TOKEN_FILE" )
  rm -f "$NANO_DENY_FILE"
}

# nano METHOD PATH [json-body]: one API call; prints the reply's "data" as JSON.
# Logs in when needed and once more if the cached session has expired.
nano() {
  local method=$1 path=$2 body=${3:-} try reply http code args
  for try in 1 2 3; do
    [ -s "$NANO_TOKEN_FILE" ] || nano_login || return $?
    ff_tls "$NANO_BASE" || return 1
    args=(-K - -sS --max-time "$NANO_TIMEOUT" -X "$method" -w '\n%{http_code}')
    [ -n "$body" ] && args+=(-H 'Content-Type: application/json' --data-raw "$body")
    reply=$(printf 'header = "Cookie: nano-kvm-token=%s"\n' "$(cat "$NANO_TOKEN_FILE")" | ff_curl "${args[@]}" "$NANO_BASE$path") \
      || { log_error "$method $path: cannot reach $BMC_ENDPOINT"; return 1; }
    http=${reply##*$'\n'}; reply=${reply%$'\n'*}
    if [ "$http" = 401 ]; then rm -f "$NANO_TOKEN_FILE"; continue; fi
    case "$http" in 30[1278]) nano_follow_https && continue
                              log_error "$method $path: unexpected redirect from $BMC_ENDPOINT"; return 1 ;; esac
    [ "$http" = 403 ] && { log_error "$method $path: this NanoKVM account is not allowed to do that (403)"; return 1; }
    code=$(jq -r '.code // "none"' <<<"$reply" 2>/dev/null)
    [ "$code" = 0 ] || { log_error "$method $path: $(jq -r '.msg // empty' <<<"$reply" 2>/dev/null) (HTTP $http, code $code)"; return 1; }
    jq -c '.data' <<<"$reply"
    return 0
  done
  log_error "$method $path: the NanoKVM keeps rejecting the session"
  return 3
}

# ---- Virtual Disk ------------------------------------------------------------------------
# The NanoKVM presents an image through its USB mass-storage function ("Virtual Disk" in its
# settings). With that function on and no image mounted, the host is handed the NanoKVM's own
# data partition: /data is then read-only on the NanoKVM (no ISO can be copied) and the host logs
# I/O errors. "Unmounting" through the image API does exactly that, and is refused while the host
# has the medium open. So the function should exist only while an image is mounted.
#   NANOKVM_VIRTUAL_DISK=auto (default)  turn it on to mount; eject, and prepare a copy, by turning it off
#   NANOKVM_VIRTUAL_DISK=manual          never switch it: mounting needs it on already, eject leaves
#                                        the data partition attached
# Switching it re-enumerates the NanoKVM's USB devices on the host (keyboard and mouse blink).
vdisk_auto() { [ "${NANOKVM_VIRTUAL_DISK:-auto}" = auto ]; }
# vdisk_state: "image" (an image is served), "raw" (the data partition is served) or "off"
vdisk_state() {
  local m d
  m=$(nano GET /api/storage/image/mounted | jq -r '.file // empty') || return $?
  [ -z "$m" ] || { echo image; return 0; }
  d=$(nano GET /api/vm/device/virtual) || return $?
  jq -r 'if .disk then "raw" else "off" end' <<<"$d"
}
# vdisk on|off. "on" leaves a served image alone. Firmware that ignores "enable" toggles
# instead, which is why the state is checked and the request sent a second time if needed.
vdisk() {
  local want=$1 try i st
  for try in 1 2; do
    st=$(vdisk_state) || return $?
    case "$want:$st" in off:off|on:raw|on:image) return 0 ;; esac
    [ "$try" = 1 ] && log_info "turning the NanoKVM's Virtual Disk $want"
    nano POST /api/vm/device/virtual "$(jq -cn --argjson e "$([ "$want" = on ] && echo true || echo false)" '{device: "disk", enable: $e}')" >/dev/null || return 1
    for i in 1 2 3 4 5; do
      sleep "${NANOKVM_VIRTUAL_DISK_SETTLE:-2}"
      st=$(vdisk_state) || return $?
      case "$want:$st" in off:off|on:raw|on:image) return 0 ;; esac
    done
  done
  log_error "the NanoKVM's Virtual Disk did not turn $want"
  return 1
}
# Detach whatever is served. auto: remove the mass-storage function; manual: the image API.
media_detach() {
  if vdisk_auto; then vdisk off; else nano POST /api/storage/image/mount '{"file":""}' >/dev/null; fi
}

# ---- Power ------------------------------------------------------------------------------
# POWER_BACKEND: atx   the NanoKVM's power button and power LED (default)
#                pdu   a UniFi PDU outlet only (unifi-pdu in the core; variables in the README)
#                none  no power control; PowerState comes from STATUS_PROBE
# PDU_FALLBACK=true (with atx): if a forced-off press leaves the LED on, cut the PDU outlet,
#                and switch the outlet back on before the next power-on.
POWER_BACKEND="${POWER_BACKEND:-atx}"
SHORT_PRESS_MS="${SHORT_PRESS_MS:-800}"
FORCE_OFF_PRESS_MS="${FORCE_OFF_PRESS_MS:-8000}"

# Asked by the shared library before it switches a PDU outlet with the instance's own key, and
# here before keys go out with the instance's SSH key: does the NanoKVM accept the caller's login?
caller_check() { nano GET /api/vm/gpio >/dev/null; }

led()   { local d; d=$(nano GET /api/vm/gpio) || return $?; jq -er 'if .pwr then "On" else "Off" end' <<<"$d"; }
press() { nano POST /api/vm/gpio "$(jq -cn --arg t "$1" --argjson d "$2" '{type: $t, duration: $d}')" >/dev/null; }

power_status() {
  case "$POWER_BACKEND" in
    atx)  led ;;
    pdu)  pdu status ;;
    none) probe_status ;;
    *) log_error "unsupported POWER_BACKEND '$POWER_BACKEND' (atx, pdu or none)"; return 1 ;;
  esac
}
# The power button is a toggle: always read the LED first, or "on" would shut a running
# machine down. Each function is a no-op when the machine is already in the wanted state.
machine_on() {
  case "$POWER_BACKEND" in
    atx)  local s; s=$(led) || return $?; [ "$s" = On ] || press power "$SHORT_PRESS_MS" ;;
    pdu)  pdu on ;;
    none) no_power_control "power on" ;;
  esac
}
machine_off() {
  case "$POWER_BACKEND" in
    atx)  local s; s=$(led) || return $?; [ "$s" = Off ] || press power "$FORCE_OFF_PRESS_MS" ;;
    pdu)  pdu off ;;
    none) no_power_control "power off" ;;
  esac
}
machine_soft_off() {
  case "$POWER_BACKEND" in
    atx)  local s; s=$(led) || return $?; [ "$s" = Off ] || press power "$SHORT_PRESS_MS" ;;
    *)    log_error "GracefulShutdown is not supported with POWER_BACKEND=$POWER_BACKEND"; return 1 ;;
  esac
}

# ---- SSH to the NanoKVM (MEDIA_MODE=ssh, key macros) ---------------------------------------
# ISOs reach /data over SSH as root, the same route scp and rsync use by hand: ff_ssh from the
# shared library, with the key from the fakefish_ssh_key secret.

# ---- Keyboard (boot macro) -----------------------------------------------------------------
# The NanoKVM's own key input is a WebSocket. Its USB keyboard is also a plain device on the
# NanoKVM (/dev/hidg0, 8-byte boot-keyboard reports), so a key sequence is turned into a small
# shell script and run there over SSH in one go: the timing between keys is kept on the device
# and is not disturbed by the network. Needs the SSH key, like MEDIA_MODE=ssh.
NANOKVM_HID_DEV="${NANOKVM_HID_DEV:-/dev/hidg0}"

# hid_sequence TOKEN...: Delete F11 Up Enter Ctrl+Alt+Delete Downx3 0x63 wait:1500
hid_sequence() {
  local steps kind x y hold gap script
  # Key names and the token grammar come from the shared library (one table for all providers).
  steps=$(ff_key_steps "$@") || return 1
  hold=$(printf '%d.%03d' $(( ${NANOKVM_KEY_HOLD_MS:-50} / 1000 )) $(( ${NANOKVM_KEY_HOLD_MS:-50} % 1000 )))
  gap=$(printf '%d.%03d' $(( ${NANOKVM_KEY_GAP_MS:-50} / 1000 )) $(( ${NANOKVM_KEY_GAP_MS:-50} % 1000 )))
  script="k() { printf \"\$1\" >> $NANOKVM_HID_DEV && sleep $hold && printf '\\000\\000\\000\\000\\000\\000\\000\\000' >> $NANOKVM_HID_DEV && sleep $gap; }"$'\n'
  while read -r kind x y; do
    case "$kind" in
      wait) script+="sleep $(printf '%d.%03d' $(( x / 1000 )) $(( x % 1000 )))"$'\n' ;;
      key)  script+="k '$(printf '\\%03o\\000\\%03o\\000\\000\\000\\000\\000' "$x" "$y")' || exit 1"$'\n' ;;
    esac
  done <<<"$steps"
  # The keys go out with the instance's SSH key, so check the caller's web login first.
  caller_check || return $?
  [ -r "$FF_SSH_KEY" ] || { log_error "key macros need the SSH key ($FF_SSH_KEY)"; return 1; }
  # A write to the keyboard device waits for the host to fetch it: with the machine off it
  # would wait for ever, so the whole sequence has a time limit.
  FF_SSH_TIME_LIMIT="${BOOT_MACRO_TIMEOUT:-120}" ff_ssh "$script" \
    || { log_error "sending keys through $BMC_ENDPOINT failed"; return 1; }
}
