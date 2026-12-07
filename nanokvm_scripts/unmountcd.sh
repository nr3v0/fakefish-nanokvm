#!/bin/bash
# Detach the virtual CD. Succeeds if nothing is mounted. By default this turns the NanoKVM's
# Virtual Disk function off (see common.sh): left on with no image, it hands the host the
# NanoKVM's data partition and the host logs I/O errors.
#   MEDIA_REMOVE_ON_EJECT=true also deletes the image from the NanoKVM.
. "$(dirname "$0")/common.sh"
ff_lock "media-$BMC_ENDPOINT" 120 || exit 1
mounted=$(nano GET /api/storage/image/mounted | jq -r '.file // empty') || exit $?
if [ -z "$mounted" ]; then
  log_info "nothing is mounted"
  if vdisk_auto; then vdisk off || exit 1; fi
  exit 0
fi
media_detach || exit 1
if is_true "${MEDIA_REMOVE_ON_EJECT:-}"; then
  nano POST /api/storage/image/delete "$(jq -cn --arg f "$mounted" '{file: $f}')" >/dev/null || log_error "could not delete $mounted"
fi
exit 0
