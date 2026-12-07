#!/bin/bash
# Prints the image the NanoKVM has mounted as its virtual disk, or nothing if none is.
# FakeFish runs this for GET VirtualMedia/Cd, so the answer survives a container restart.
. "$(dirname "$0")/common.sh"
mounted=$(nano GET /api/storage/image/mounted | jq -r '.file // empty') || exit $?
[ -z "$mounted" ] || basename "$mounted"
