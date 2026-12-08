#!/bin/bash
# Power on and return once the power LED is on. No-op if it is already on.
. "$(dirname "$0")/common.sh"
if [ "$POWER_BACKEND" = atx ] && is_true "${PDU_FALLBACK:-}" && [ "$(pdu status)" = Off ]; then
  log_info "the PDU outlet is off (left so by a forced power-off); switching it back on"
  pdu on || exit $?
  sleep "${PDU_SETTLE_SECONDS:-5}"
fi
if [ "$(power_status)" = On ]; then
  log_info "machine behind $BMC_ENDPOINT is already on"
  exit 0
fi
machine_on || exit $?
wait_for_state On "${POWER_WAIT_SECONDS:-30}" || exit 1
bootonce_after_poweron
