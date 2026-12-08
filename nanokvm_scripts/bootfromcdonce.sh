#!/bin/bash
# "Boot once from CD". A NanoKVM cannot set a one-time boot override, so this follows
# BOOT_ONCE_STRATEGY (see the shared library):
#   passive (default)  nothing to do: the boot order puts the USB CD first, or the disk is blank
#   macro              arm the boot-menu key macro named by BOOT_MACRO; poweron.sh / restart.sh
#                      play it right after the next real power-on (needs the SSH key)
# It never switches power itself: the caller (Metal3, the installer) sends its own Reset next.
. "$(dirname "$0")/common.sh"
bootonce_request
