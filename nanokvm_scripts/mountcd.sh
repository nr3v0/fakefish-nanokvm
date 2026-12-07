#!/bin/bash
# Make the ISO at $1 the NanoKVM's virtual CD and return once it is mounted.
# Does not change the machine's power state.
#   MEDIA_MODE=ssh (default)  FakeFish reads the ISO from the URL and streams it to /data on the
#                             NanoKVM over SSH as root (needs the fakefish_ssh_key secret). Nothing
#                             is stored in the container. An ISO already there is reused only if
#                             its size matches the URL's.
#   MEDIA_MODE=rsync          FakeFish downloads the ISO to MEDIA_CACHE_DIR first, then rsyncs it
#                             to /data (--inplace --no-whole-file). A rebuilt ISO then rewrites
#                             only its changed blocks on the NanoKVM's slow storage. Needs the
#                             same key, rsync on the NanoKVM, and room for one ISO in the cache
#                             (mount a volume there; the cached copy is removed afterwards).
#   MEDIA_MODE=api            the NanoKVM downloads the ISO itself through its download API.
#                             No key needed, but the API reports no sizes, so a file with the
#                             same name is reused unless MEDIA_REFRESH=true.
#   MEDIA_CDROM=true          present a CD-ROM (default); false presents a USB disk
# The NanoKVM's Virtual Disk function is switched on for the mount (NANOKVM_VIRTUAL_DISK, common.sh).
. "$(dirname "$0")/common.sh"

url="${1:?usage: mountcd.sh <iso-url>}"
case "$url" in http://*|https://*) ;; *) log_error "image URL must be http:// or https://"; exit 1 ;; esac
case "$url" in *"'"*|*" "*) log_error "image URL contains a quote or a space"; exit 1 ;; esac
name="${url%%\?*}"; name="${name%%#*}"; name="$(basename "$name")"
[[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || { log_error "unsupported file name '$name' (letters, digits, dot, dash, underscore)"; exit 1; }
dir="${NANOKVM_IMAGE_DIR:-/data}"; file="$dir/$name"
mode="${MEDIA_MODE:-ssh}"
cdrom=true; is_true "${MEDIA_CDROM:-true}" || cdrom=false

ff_lock "media-$BMC_ENDPOINT" || exit 1

mounted=$(nano GET /api/storage/image/mounted | jq -r '.file // empty') || exit $?
# Before a copy: the image must not be in use, and /data is writable only with Virtual Disk off.
unmount_first() {
  if vdisk_auto; then vdisk off || exit 1; mounted=""
  elif [ -n "$mounted" ]; then media_detach || exit 1; mounted=""; fi
}
on_device() { nano GET /api/storage/image | jq -e --arg f "$file" '(.files // []) | index($f) != null' >/dev/null; }

case "$mode" in
ssh)
  [ -r "$KVM_SSH_KEY" ] || [ -n "${KVM_SSH_BIN:-}" ] || { log_error "no SSH key at $KVM_SSH_KEY: provide the fakefish_ssh_key secret, or set MEDIA_MODE=api"; exit 1; }
  want_size=$(curl -sILk --max-time 20 "$url" | tr -d '\r' | awk 'tolower($1)=="content-length:"{v=$2} END{print v}')
  have_size=$(kvm_ssh "wc -c < '$file' 2>/dev/null" | tr -dc '0-9')
  if [ -n "$have_size" ] && [ "$have_size" != 0 ] && { [ -z "$want_size" ] || [ "$want_size" = "$have_size" ]; } && ! is_true "${MEDIA_REFRESH:-}"; then
    log_info "$name is already on the NanoKVM ($have_size bytes)"
  else
    unmount_first
    log_info "streaming $url to $file on the NanoKVM over SSH"
    curl -fsSLk --max-time "${MEDIA_DOWNLOAD_TIMEOUT:-1700}" "$url" | kvm_ssh "cat > '$file.part' && mv '$file.part' '$file'" \
      || { log_error "copying the ISO to the NanoKVM failed"; exit 1; }
    got=$(kvm_ssh "wc -c < '$file'" | tr -dc '0-9')
    [ -z "$want_size" ] || [ "$got" = "$want_size" ] || { log_error "$file is $got bytes on the NanoKVM, expected $want_size"; exit 1; }
  fi ;;
rsync)
  [ -r "$KVM_SSH_KEY" ] || [ -n "${KVM_RSYNC_BIN:-}" ] || { log_error "no SSH key at $KVM_SSH_KEY: provide the fakefish_ssh_key secret"; exit 1; }
  cache="${MEDIA_CACHE_DIR:-$FAKEFISH_STATE_DIR/cache}"; mkdir -p "$cache" || exit 1
  trap 'rm -f "$cache/$name"' EXIT
  log_info "downloading $url to $cache"
  curl -fsSLk --max-time "${MEDIA_DOWNLOAD_TIMEOUT:-1700}" -o "$cache/$name" "$url" || { log_error "download failed"; exit 1; }
  unmount_first   # rsync rewrites the file in place
  log_info "rsyncing $name to the NanoKVM"
  "${KVM_RSYNC_BIN:-rsync}" --inplace --no-whole-file --timeout=60 \
      -e "ssh -i $KVM_SSH_KEY -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=$FAKEFISH_STATE_DIR/known_hosts" \
      "$cache/$name" "${KVM_SSH_USER:-root}@${BMC_ENDPOINT#*://}:$file" \
    || { log_error "rsync to the NanoKVM failed"; exit 1; } ;;
api)
  if on_device && ! is_true "${MEDIA_REFRESH:-}"; then
    log_info "$name is already on the NanoKVM"
  else
    unmount_first
    log_info "the NanoKVM is downloading $url"
    nano POST /api/download/image "$(jq -cn --arg f "$url" '{file: $f}')" >/dev/null || { log_error "the NanoKVM refused the download"; exit 1; }
    deadline=$((SECONDS + ${MEDIA_DOWNLOAD_TIMEOUT:-1700}))
    while :; do
      sleep "${MEDIA_POLL_SECONDS:-5}"
      st=$(nano GET /api/download/image/status | jq -r '.status // empty') || exit $?
      case "$st" in
        idle|"") break ;;
        failed|error) log_error "the NanoKVM reported a failed download"; exit 1 ;;
      esac
      (( SECONDS < deadline )) || { log_error "download did not finish in time"; exit 1; }
    done
    on_device || { log_error "$file is not on the NanoKVM after the download"; exit 1; }
  fi ;;
*) log_error "unsupported MEDIA_MODE '$mode' (ssh, rsync or api)"; exit 1 ;;
esac

if [ "$mounted" = "$file" ]; then
  log_info "$name is already mounted"
  exit 0
fi
if vdisk_auto; then vdisk on || exit 1; fi
nano POST /api/storage/image/mount "$(jq -cn --arg f "$file" --argjson c "$cdrom" '{file: $f, cdrom: $c}')" >/dev/null || { log_error "mounting $name failed (is Virtual Disk on in the NanoKVM's settings?)"; exit 1; }
now=$(nano GET /api/storage/image/mounted | jq -r '.file // empty')
[ "$now" = "$file" ] || { log_error "the NanoKVM does not report $name as mounted"; exit 1; }
log_info "mounted $name"
