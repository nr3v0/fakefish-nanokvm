#!/bin/bash
# Shared helper for the FakeFish NanoKVM provider.
# FakeFish exports BMC_ENDPOINT (--remote-bmc: the NanoKVM address) and BMC_USERNAME /
# BMC_PASSWORD (the caller's Basic Auth), which the NanoKVM itself checks at login.
set -o pipefail
: "${BMC_ENDPOINT:?BMC_ENDPOINT not set}" "${BMC_USERNAME:?BMC_USERNAME not set}"
. "${FAKEFISH_LIB:-/opt/fakefish/lib/fakefish-lib.sh}"

# NanoKVM serves plain HTTP unless TLS was turned on; give https://... to override.
case "$BMC_ENDPOINT" in *://*) NANO_BASE="${BMC_ENDPOINT%/}" ;; *) NANO_BASE="http://$BMC_ENDPOINT" ;; esac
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
  local enc body reply code token hdr
  enc=$(printf '%s' "${BMC_PASSWORD:-}" | openssl enc -aes-256-cbc -md md5 -salt -pass "pass:$NANO_PASSPHRASE" -base64 -A 2>/dev/null) \
    || { log_error "could not encrypt the password (is openssl installed?)"; return 1; }
  body=$(jq -cn --arg u "$BMC_USERNAME" --arg p "$enc" '{username: $u, password: ($p | @uri)}')
  hdr=$(mktemp)
  reply=$(printf '%s' "$body" | curl -sS -k --max-time "$NANO_TIMEOUT" -D "$hdr" -H 'Content-Type: application/json' --data @- "$NANO_BASE/api/auth/login") \
    || { rm -f "$hdr"; log_error "cannot reach $BMC_ENDPOINT"; return 1; }
  code=$(jq -r '.code // "none"' <<<"$reply" 2>/dev/null)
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
  for try in 1 2; do
    [ -s "$NANO_TOKEN_FILE" ] || nano_login || return $?
    args=(-K - -sS -k --max-time "$NANO_TIMEOUT" -X "$method" -w '\n%{http_code}')
    [ -n "$body" ] && args+=(-H 'Content-Type: application/json' --data-raw "$body")
    reply=$(printf 'header = "Cookie: nano-kvm-token=%s"\n' "$(cat "$NANO_TOKEN_FILE")" | curl "${args[@]}" "$NANO_BASE$path") \
      || { log_error "$method $path: cannot reach $BMC_ENDPOINT"; return 1; }
    http=${reply##*$'\n'}; reply=${reply%$'\n'*}
    if [ "$http" = 401 ]; then rm -f "$NANO_TOKEN_FILE"; continue; fi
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

# ---- SSH to the NanoKVM (MEDIA_MODE=ssh) ---------------------------------------------------
# ISOs reach /data over SSH as root, the same route scp and rsync use by hand.
KVM_SSH_KEY="${KVM_SSH_KEY:-/opt/fakefish/.ssh/id_rsa_kvm}"
kvm_ssh() {
  ${KVM_SSH_TIME_LIMIT:+timeout "$KVM_SSH_TIME_LIMIT"} "${KVM_SSH_BIN:-ssh}" -i "$KVM_SSH_KEY" -o BatchMode=yes -o ConnectTimeout=10 \
    -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$FAKEFISH_STATE_DIR/known_hosts" \
    "${KVM_SSH_USER:-root}@${BMC_ENDPOINT#*://}" "$@"
}

# ---- Keyboard (boot macro) -----------------------------------------------------------------
# The NanoKVM's own key input is a WebSocket. Its USB keyboard is also a plain device on the
# NanoKVM (/dev/hidg0, 8-byte boot-keyboard reports), so a key sequence is turned into a small
# shell script and run there over SSH in one go: the timing between keys is kept on the device
# and is not disturbed by the network. Needs the SSH key, like MEDIA_MODE=ssh.
NANOKVM_HID_DEV="${NANOKVM_HID_DEV:-/dev/hidg0}"

# hid_code NAME: USB HID usage ID (keyboard page), decimal.
hid_code() {
  local k="${1,,}"
  case "$k" in
    enter|return) echo 40 ;; esc|escape) echo 41 ;; backspace) echo 42 ;; tab) echo 43 ;; space) echo 44 ;;
    insert) echo 73 ;; home) echo 74 ;; pageup) echo 75 ;; delete|del) echo 76 ;; end) echo 77 ;; pagedown) echo 78 ;;
    right) echo 79 ;; left) echo 80 ;; down) echo 81 ;; up) echo 82 ;;
    kpenter) echo 88 ;; kpdelete|kpdel) echo 99 ;;
    f[1-9]|f1[0-2]) echo $((57 + ${k#f})) ;;
    [a-z]) echo $(( $(printf '%d' "'$k") - 93 )) ;;
    [1-9]) echo $((29 + k)) ;; 0) echo 39 ;;
    0x[0-9a-f][0-9a-f]) echo $((k)) ;;
    *) return 1 ;;
  esac
}
hid_modifier() {
  case "${1,,}" in
    ctrl|control) echo 1 ;; shift) echo 2 ;; alt) echo 4 ;; meta|win|super) echo 8 ;;
    rctrl) echo 16 ;; rshift) echo 32 ;; ralt|altgr) echo 64 ;; rmeta) echo 128 ;;
    *) return 1 ;;
  esac
}

# hid_sequence TOKEN...: Delete F11 Up Enter Ctrl+Alt+Delete Downx3 0x63 wait:1500
hid_sequence() {
  local tok n i part mod code bit hold gap script
  hold=$(printf '%d.%03d' $(( ${NANOKVM_KEY_HOLD_MS:-50} / 1000 )) $(( ${NANOKVM_KEY_HOLD_MS:-50} % 1000 )))
  gap=$(printf '%d.%03d' $(( ${NANOKVM_KEY_GAP_MS:-50} / 1000 )) $(( ${NANOKVM_KEY_GAP_MS:-50} % 1000 )))
  script="k() { printf \"\$1\" >> $NANOKVM_HID_DEV && sleep $hold && printf '\\000\\000\\000\\000\\000\\000\\000\\000' >> $NANOKVM_HID_DEV && sleep $gap; }"$'\n'
  for tok in "$@"; do
    case "${tok,,}" in
      wait:*) [[ "${tok#*:}" =~ ^[0-9]+$ ]] || { log_error "bad wait '$tok'"; return 1; }
              script+="sleep $(printf '%d.%03d' $(( ${tok#*:} / 1000 )) $(( ${tok#*:} % 1000 )))"$'\n'; continue ;;
    esac
    n=1
    if [[ "$tok" =~ ^(.+)[xX]([0-9]+)$ ]] && ! hid_code "$tok" >/dev/null; then
      tok="${BASH_REMATCH[1]}"; n="${BASH_REMATCH[2]}"
    fi
    mod=0
    while [[ "$tok" == *+* ]]; do
      part="${tok%%+*}"; tok="${tok#*+}"
      bit=$(hid_modifier "$part") || { log_error "unknown modifier '$part'"; return 1; }
      mod=$((mod | bit))
    done
    code=$(hid_code "$tok") || { log_error "unknown key '$tok'"; return 1; }
    for ((i = 0; i < n; i++)); do
      script+="k '$(printf '\\%03o\\000\\%03o\\000\\000\\000\\000\\000' "$mod" "$code")' || exit 1"$'\n'
    done
  done
  # The keys go out with the instance's SSH key, so check the caller's web login first.
  nano GET /api/vm/gpio >/dev/null || return $?
  [ -r "$KVM_SSH_KEY" ] || { log_error "key macros need the SSH key ($KVM_SSH_KEY)"; return 1; }
  # A write to the keyboard device waits for the host to fetch it: with the machine off it
  # would wait for ever, so the whole sequence has a time limit.
  KVM_SSH_TIME_LIMIT="${BOOT_MACRO_TIMEOUT:-120}" kvm_ssh "$script" \
    || { log_error "sending keys through $BMC_ENDPOINT failed"; return 1; }
}
