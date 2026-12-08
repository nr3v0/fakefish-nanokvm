#!/bin/bash
# Hard power off (ForceOff): hold the power button, and return once the power LED is off.
# This is the fencing path, so it only reports success when the LED really went out.
. "$(dirname "$0")/common.sh"
machine_off || exit $?
wait_for_state Off "${POWER_WAIT_SECONDS:-20}" && exit 0
if [ "$POWER_BACKEND" = atx ] && is_true "${PDU_FALLBACK:-}"; then
  log_info "still on after the forced press; cutting the PDU outlet"
  pdu off || exit $?
  wait_for_state Off "${POWER_WAIT_SECONDS:-20}"
else
  exit 1
fi
