#!/bin/bash
# "Boot once from CD". A NanoKVM cannot set a one-time boot override, and these scripts cannot
# send keys to it yet, so only BOOT_ONCE_STRATEGY=passive is offered: put the USB CD ahead of
# the disk in the firmware boot order once, and mounting the ISO is what boots it.
. "$(dirname "$0")/common.sh"
if [ "${BOOT_ONCE_STRATEGY:-passive}" != passive ]; then
  log_error "BOOT_ONCE_STRATEGY=${BOOT_ONCE_STRATEGY} is not available for NanoKVM (no key input yet); use passive"
  exit 1
fi
bootonce_request
