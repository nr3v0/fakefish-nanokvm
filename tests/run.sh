#!/bin/bash
# Exercises every script against tests/fake-nanokvm.py and tests/fake-ssh.
# No NanoKVM and no container needed:  tests/run.sh
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d); port=$((20000 + RANDOM % 20000))
export FAKEFISH_LIB="${FAKEFISH_LIB:-$here/../fakefish-ipmi/lib/fakefish-lib.sh}" FAKEFISH_STATE_DIR="$work/state"
export BMC_ENDPOINT="127.0.0.1:$port" BMC_USERNAME=admin BMC_PASSWORD='p@ss "w0rd'
export KVM_SSH_BIN="$here/tests/fake-ssh" FAKE_DATA="$work/data" MEDIA_POLL_SECONDS=0 RESTART_OFF_SECONDS=0
export SHORT_PRESS_MS=1 FORCE_OFF_PRESS_MS=2 NANOKVM_VIRTUAL_DISK_SETTLE=0
python3 "$here/tests/fake-nanokvm.py" "$port" "$work" & srv=$!
trap 'kill $srv 2>/dev/null; rm -r "$work"' EXIT
for i in 1 2 3 4 5 6 7 8 9 10; do curl -s -o /dev/null "http://127.0.0.1:$port/iso/x" && break; sleep 0.2; done
: > "$work/calls.log"; : > "$work/logins"
s="$here/nanokvm_scripts"; fails=0
check() { # description, expected exit code (or "fail" for any non-zero), command...
  local what=$1 want=$2; shift 2
  "$@" >"$work/out" 2>"$work/err"; local rc=$?
  if [ "$rc" = "$want" ] || { [ "$want" = fail ] && [ "$rc" != 0 ]; }; then echo "ok    $what"
  else echo "FAIL  $what (exit $rc, wanted $want)"; sed 's/^/        /' "$work/err"; fails=$((fails + 1)); fi
}
expect() { eval "$1" || { echo "FAIL  expected: $1"; fails=$((fails + 1)); }; }
logins() { wc -c < "$work/logins" | tr -d ' '; }
presses() { grep -c "POST /api/vm/gpio" "$work/calls.log"; }
iso="http://127.0.0.1:$port/iso/cluster-agent.x86_64.iso?v=2"

check "login encrypts the password the way the device expects" 0 "$s/status.sh"; expect '[ "$(cat $work/out)" = Off ]'
check "the session is reused"                    0 "$s/status.sh";             expect '[ "$(logins)" = 1 ]'
check "the token file is private"                0 true;                       expect '[ "$(stat -c %a $work/state/nanokvm-token-*)" = 600 ]'
touch "$work/expire-once"
check "an expired session logs in again"         0 "$s/status.sh";             expect '[ "$(logins)" = 2 ]'
check "a wrong password is refused (exit 3)"     3 env BMC_PASSWORD=wrong "$s/status.sh"
check "and is not sent to the device twice"      3 env BMC_PASSWORD=wrong "$s/status.sh"; expect '[ "$(logins)" = 3 ]'
check "exit 3 from power on"                     3 env BMC_PASSWORD=wrong "$s/poweron.sh"
check "exit 3 from media status"                 3 env BMC_PASSWORD=wrong "$s/mediastatus.sh"; expect '[ "$(logins)" = 3 ]'
check "the right password still works meanwhile" 0 "$s/status.sh";             expect '[ "$(logins)" = 3 ]'
check "power on presses the button"              0 "$s/poweron.sh";            expect '[ "$(presses)" = 1 ]'
check "power on when on does not press again"    0 "$s/poweron.sh";            expect '[ "$(presses)" = 1 ]'
check "graceful shutdown is a short press"       0 "$s/gracefulshutdown.sh";   expect 'grep -q "\"duration\": 1, \"type\": \"power\"" $work/calls.log'
check "graceful shutdown when off does nothing"  0 "$s/gracefulshutdown.sh";   expect '[ "$(presses)" = 2 ]'
check "power off when off does not press"        0 "$s/poweroff.sh";           expect '[ "$(presses)" = 2 ]'
"$s/poweron.sh" 2>/dev/null
check "power off is a long press"                0 "$s/poweroff.sh";           expect 'grep -q "\"duration\": 2, \"type\": \"power\"" $work/calls.log'
"$s/poweron.sh" 2>/dev/null; : > "$work/calls.log"
check "restart: forced off, then on"             0 "$s/restart.sh";            expect '[ "$(presses)" = 2 ] && [ "$(cat $work/out)" = "" ]'
check "restart from off just powers on"          0 bash -c "'$s/poweroff.sh' && '$s/restart.sh' && '$s/status.sh'"; expect '[ "$(cat $work/out)" = On ]'
check "restart with the reset button"            0 env RESTART_METHOD=reset "$s/restart.sh"; expect 'grep -q "\"type\": \"reset\"" $work/calls.log'
touch "$work/stuck"
check "power off fails if the LED stays on"      fail env POWER_WAIT_SECONDS=2 "$s/poweroff.sh"
rm "$work/stuck"; : > "$work/calls.log"
check "mount streams the ISO over SSH"           0 "$s/mountcd.sh" "$iso"
expect '[ "$(wc -c < $work/data/cluster-agent.x86_64.iso)" = 4096 ] && grep -q "POST /api/storage/image/mount {\"cdrom\": true, \"file\": \"/data/cluster-agent.x86_64.iso\"}" $work/calls.log'
expect '! ls $work/data | grep -q part'
expect 'grep -q "POST /api/vm/device/virtual {\"device\": \"disk\", \"enable\": true}" $work/calls.log'
: > "$work/calls.log"
check "mounting it again copies nothing"         0 "$s/mountcd.sh" "$iso";     expect '! grep -q "cat >" $work/calls.log && ! grep -q "image/mount \|POST /api/vm/device" $work/calls.log'
head -c 100 /dev/zero > "$work/data/cluster-agent.x86_64.iso"; : > "$work/calls.log"
check "a same-named ISO of another size is replaced" 0 "$s/mountcd.sh" "$iso"
expect '[ "$(wc -c < $work/data/cluster-agent.x86_64.iso)" = 4096 ]'
expect '[ "$(grep "POST /api/vm/device/virtual\|cat >" $work/calls.log | sed "s/.*enable\": //; s/}.*//; s/.*cat >.*/copy/" | tr "\n" " ")" = "false copy true " ]'
check "media status prints the mounted image"    0 "$s/mediastatus.sh";        expect '[ "$(cat $work/out)" = cluster-agent.x86_64.iso ]'
check "mount never presses a button"             0 true;                       expect '! grep -q "vm/gpio {" $work/calls.log'
touch "$work/in-use"; : > "$work/calls.log"
check "unmount turns Virtual Disk off, even with the medium in use" 0 "$s/unmountcd.sh"
expect 'grep -q "\"enable\": false" $work/calls.log && ! grep -q "image/mount " $work/calls.log'
check "media status prints nothing when empty"   0 "$s/mediastatus.sh";        expect '[ ! -s $work/out ]'
check "manual mode: mount fails with Virtual Disk off" 1 env NANOKVM_VIRTUAL_DISK=manual "$s/mountcd.sh" "$iso"
touch "$work/old-firmware"
check "firmware that only toggles: mount"        0 "$s/mountcd.sh" "$iso";     expect '[ "$(cat $work/out)" = "" ]'
check "firmware that only toggles: unmount"      0 "$s/unmountcd.sh"
check "firmware that only toggles: nothing left" 0 "$s/mediastatus.sh";        expect '[ ! -s $work/out ]'
rm "$work/old-firmware" "$work/in-use"
check "unmount with nothing mounted"             0 "$s/unmountcd.sh"
check "media status prints nothing when empty"   0 "$s/mediastatus.sh";        expect '[ ! -s $work/out ]'
check "api mode lets the device download"        0 env MEDIA_MODE=api "$s/mountcd.sh" "http://127.0.0.1:$port/iso/other.iso"
expect 'grep -q "POST /api/download/image {\"file\": \"http://127.0.0.1:'$port'/iso/other.iso\"}" $work/calls.log && [ -f $work/data/other.iso ]'
check "rsync mode downloads, then rsyncs in place" 0 env MEDIA_MODE=rsync KVM_RSYNC_BIN="$here/tests/fake-rsync" "$s/mountcd.sh" "http://127.0.0.1:$port/iso/third.iso"
expect 'grep -q "rsync --inplace --no-whole-file" $work/calls.log && [ "$(wc -c < $work/data/third.iso)" = 4096 ] && [ -z "$(ls $work/state/cache)" ]'
check "unmount can delete the image"             0 env MEDIA_REMOVE_ON_EJECT=true "$s/unmountcd.sh"; expect '[ ! -f $work/data/third.iso ]'
check "mount rejects odd file names"             1 "$s/mountcd.sh" "http://127.0.0.1:$port/iso/a%20b.iso"
check "mount rejects a non-http URL"             1 "$s/mountcd.sh" "file:///etc/passwd"
check "boot once, passive"                       0 "$s/bootfromcdonce.sh"
# key macro: the fake ssh runs the generated script locally, with a file as the keyboard device
export NANOKVM_HID_DEV="$work/hid" NANOKVM_KEY_HOLD_MS=0 NANOKVM_KEY_GAP_MS=0 KVM_SSH_KEY="$work/key"
: > "$work/key"; : > "$work/hid"
hex() { od -An -v -tx1 "$work/hid" | tr -d ' \n'; }
check "keys: one key is a press and a release"   0 bash -c ". '$s/common.sh'; hid_sequence Enter"
expect '[ "$(hex)" = 00002800000000000000000000000000 ]'
: > "$work/hid"
check "keys: chords, repeats, raw codes, waits"  0 bash -c ". '$s/common.sh'; hid_sequence Ctrl+Alt+Delete wait:1 Downx2 0x63 x F11"
expect '[ "$(hex | sed "s/\(................\)0000000000000000/\1 /g")" = "05004c0000000000 0000510000000000 0000510000000000 0000630000000000 00001b0000000000 0000440000000000 " ]'
check "keys: an unknown key sends nothing"       1 bash -c ". '$s/common.sh'; : > '$work/hid'; hid_sequence Enter Bogus"
expect '[ ! -s $work/hid ]'
check "keys: need the SSH key"                   1 env KVM_SSH_KEY=/nonexistent bash -c ". '$s/common.sh'; hid_sequence Enter"
check "keys: a wrong web login sends nothing"    3 env BMC_PASSWORD=wrong FAKEFISH_STATE_DIR="$work/state2" bash -c ". '$s/common.sh'; hid_sequence Enter"
expect '[ ! -s $work/hid ]'
echo On > "$work/led" 2>/dev/null
check "boot once, macro: arms"                   0 env BOOT_ONCE_STRATEGY=macro "$s/bootfromcdonce.sh"
expect '[ -f $work/state/bootonce-armed ] && [ ! -s $work/hid ]'
check "armed macro plays after a restart"        0 env BOOT_MACRO_START_DELAY_MS=0 BOOT_MACRO_ENTER_COUNT=1 BOOT_MACRO_ENTER_INTERVAL_MS=0 BOOT_MACRO_MENU_DELAY_MS=0 BOOT_MACRO_NAV_INTERVAL_MS=0 BOOT_MACRO_CONFIRM_DELAY_MS=0 BOOT_MACRO_CONFIRM_INTERVAL_MS=0 "$s/restart.sh"
expect '[ ! -f $work/state/bootonce-armed ] && hex | grep -q "^0000630000000000"'
check "no power control: power off is refused"   1 env POWER_BACKEND=none STATUS_PROBE=fixed:On "$s/poweroff.sh"
expect '! grep -rq "w0rd" $work/calls.log $work/state'
# HTTPS turned on at the device: every HTTP request is redirected. That is not a rejected login.
touch "$work/https-only"
check "a redirect to HTTPS is followed, not taken for a bad login" 1 env FAKEFISH_STATE_DIR="$work/state6" FAKEFISH_LOCK_DIR="$work/locks6" "$s/status.sh"
expect 'grep -q "redirects to HTTPS" $work/err && ls $work/locks6/nanokvm-https-* >/dev/null && ! ls $work/state6/nanokvm-denied-* 2>/dev/null'
unlink "$work/https-only"
# PDU fallback: the outlet is switched with the instance's key, so the NanoKVM has to accept the
# caller's login first. A fake unifi-pdu records what it was asked to do.
mkdir -p "$work/bin" "$work/locks"
cat > "$work/bin/unifi-pdu" <<'EOF3'
#!/bin/bash
echo "pdu $*" >> "$FAKE_DIR/calls.log"; [ "$1" = status ] && cat "$FAKE_DIR/outlet"; exit 0
EOF3
chmod +x "$work/bin/unifi-pdu"; echo Off > "$work/outlet"; : > "$work/calls.log"
pdu="env FAKE_DIR=$work PDU_FALLBACK=true UNIFI_PDU_BIN=$work/bin/unifi-pdu FAKEFISH_LOCK_DIR=$work/locks"
check "pdu fallback: a wrong login does not switch the outlet on" 3 $pdu BMC_PASSWORD=wrong FAKEFISH_STATE_DIR="$work/state3" "$s/poweron.sh"
expect 'grep -q "pdu status" $work/calls.log && ! grep -q "pdu on" $work/calls.log'
check "pdu only: a wrong login does not cut the outlet"          3 $pdu POWER_BACKEND=pdu BMC_PASSWORD=wrong FAKEFISH_STATE_DIR="$work/state4" "$s/poweroff.sh"
expect '! grep -q "pdu off" $work/calls.log'
check "pdu only: restart with a wrong login"                     3 $pdu POWER_BACKEND=pdu BMC_PASSWORD=wrong FAKEFISH_STATE_DIR="$work/state5" "$s/restart.sh"
expect '! grep -q "pdu cycle" $work/calls.log'
check "pdu fallback: the right login switches the outlet on"     0 $pdu "$s/poweron.sh"
expect 'grep -q "pdu on" $work/calls.log'
echo; [ "$fails" = 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
