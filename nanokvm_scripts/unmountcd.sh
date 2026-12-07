#!/bin/bash
# Detach the virtual CD. Succeeds if nothing is mounted. Leaving the virtual disk attached
# after an install has caused I/O errors on a host, so callers should always eject.
#   MEDIA_REMOVE_ON_EJECT=true also deletes the image from the NanoKVM.
. "$(dirname "$0")/common.sh"
ff_lock "media-$BMC_ENDPOINT" 120 || exit 1
mounted=$(nano GET /api/storage/image/mounted | jq -r '.file // empty') || exit $?
if [ -z "$mounted" ]; then
  log_info "nothing is mounted"
  exit 0
fi
nano POST /api/storage/image/mount '{"file":""}' >/dev/null || exit 1
if is_true "${MEDIA_REMOVE_ON_EJECT:-}"; then
  nano POST /api/storage/image/delete "$(jq -cn --arg f "$mounted" '{file: $f}')" >/dev/null || log_error "could not delete $mounted"
fi
exit 0
