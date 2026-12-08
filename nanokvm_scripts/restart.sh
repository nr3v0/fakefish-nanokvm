#!/bin/bash
# Hard restart whether the machine is on or off.
#   RESTART_METHOD=powercycle (default)  forced off, wait, power on. Needs only the power button.
#   RESTART_METHOD=reset                 press the reset button, if it is wired to the NanoKVM.
. "$(dirname "$0")/common.sh"
if [ "$POWER_BACKEND" != atx ]; then
  case "$POWER_BACKEND" in
    pdu)  PDU_CYCLE_SECONDS="${RESTART_OFF_SECONDS:-10}" pdu cycle || exit $? ;;
    *)    no_power_control "restart"; exit 1 ;;
  esac
elif [ "$(power_status)" = On ] && [ "${RESTART_METHOD:-powercycle}" = reset ]; then
  press reset "$SHORT_PRESS_MS" || exit $?
else
  "$(dirname "$0")/poweroff.sh" || exit 1
  sleep "${RESTART_OFF_SECONDS:-3}"
  machine_on || exit $?
fi
wait_for_state On "${POWER_WAIT_SECONDS:-30}" || exit 1
bootonce_after_poweron
