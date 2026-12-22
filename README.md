# fakefish-nanokvm

FakeFish (Redfish shim) in front of a Sipeed NanoKVM. Power comes from the NanoKVM's power button
and power LED; virtual media is an ISO in `/data` on the device. Builds on the shared core from
`fakefish-ipmi` (`make core`).

State on 2026-12-03: the image builds and `make test` passes against a fake NanoKVM API, which
includes decrypting the login the way the device does. On a real NanoKVM the **read paths are
confirmed**: login, `PowerState` through the full Redfish stack, the storage listing, the mounted-image
query and the download status, and the device has `rsync`, `wget`, `wc`, `cat` and `mv`. **Not yet run on
a real unit:** button presses, copying an ISO, mounting and unmounting.

## Layout

| Path | What |
|---|---|
| `nanokvm_scripts/` | The eight contract scripts, `mediastatus.sh`, `common.sh`, the container entrypoint |
| `dc-module/` | Control of a JetKVM DC power module from the NanoKVM itself (see below); not part of the image |
| `tests/` | `fake-nanokvm.py`, `fake-ssh`, `fake-rsync` and `run.sh`, `dc-module.py` (`make test`) |
| `quadlet.mk`, `quadlet/` | `make run` (throw-away containers) and the Quadlet units; the same file in every provider |
| `VERSION`, `CHANGELOG.md` | The release number and what changed |
| `quadlet/`, `quadlet.mk` | Quadlet template and the `render` / `install` targets |
| `.github/workflows/` | Build and push on a version tag |

## Quick start

```sh
make -C ../fakefish-ipmi core          # the shared base image
make test && make build                # localhost/fakefish-nanokvm:latest
podman secret create fakefish_ssh_key ~/.ssh/<key authorised for root on the NanoKVMs>
cp .env.example .env && $EDITOR .env    # INSTANCES
make run RUN_FLAGS="--secret fakefish_ssh_key,type=mount,uid=1024,gid=1024,mode=400"
curl -sk -u admin:"$NANOKVM_PASSWORD" https://localhost:19201/redfish/v1/Systems/1 | jq .PowerState
```

## Secrets

A NanoKVM has three:

| Secret | Used for | How it reaches FakeFish |
|---|---|---|
| Web UI username | API login | Basic Auth user of each Redfish request |
| Web UI password | API login | Basic Auth password of each Redfish request |
| Root SSH private key | Copying ISOs to `/data` (`MEDIA_MODE=ssh`, `rsync`) | podman secret mounted as `fakefish_ssh_key`, or `FAKEFISH_SSH_KEY` |

The user and password are never set on the container: FakeFish passes on what the caller sends, so
they live wherever the caller keeps BMC credentials (for Metal3, the BareMetalHost's BMC secret).

## Behaviour worth knowing

- **Login.** The NanoKVM wants the password AES-encrypted with a fixed public passphrase; the
  scripts do that with `openssl`. The session token is cached per device, user and password, so
  polling `PowerState` does not log in each time.
- **Lockout protection.** A NanoKVM locks the account after repeated failed logins. Once a login
  is rejected, the same credentials are not sent again for `NANOKVM_DENY_SECONDS` (120).
- **The power button is a toggle.** Every power script reads the LED first and presses only if
  the state is not already what was asked for.
- **`ForceOff`** holds the button for 8 s and succeeds only when the LED goes out. With
  `PDU_FALLBACK=true` it then cuts a UniFi PDU outlet, and the next power-on switches it back on.
- **Restart** is forced-off then on, which needs only the power button. `RESTART_METHOD=reset`
  uses the reset button if yours is wired.
- **Media** goes to `/data` over SSH as root, the same route `scp` and `rsync` use by hand:

  | `MEDIA_MODE` | How | Needs |
  |---|---|---|
  | `ssh` (default) | FakeFish streams the URL to the NanoKVM; nothing is stored in the container. An ISO already there is reused only if its size matches. | SSH key |
  | `rsync` | FakeFish downloads to `MEDIA_CACHE_DIR`, then `rsync --inplace --no-whole-file`. A rebuilt ISO rewrites only its changed blocks. | SSH key, rsync on the NanoKVM, room for one ISO |
  | `api` | The NanoKVM downloads the ISO itself. | Firmware with the download API (present on the unit checked; a download itself is untried) |

- **Always eject after an install.** A virtual disk left attached has caused I/O errors on a host.
- **Boot once from CD** is `passive` by default: put the USB CD ahead of the disk in the firmware boot
  order. `BOOT_ONCE_STRATEGY=macro` arms a key macro instead, played right after the next power-on or
  restart, as in the other providers (`BOOT_MACRO`, the `BOOT_MACRO_*` variables, profiles in the core's
  `lib/macros/`). The NanoKVM's own key input is a WebSocket; the macro does not use it. The NanoKVM's USB
  keyboard is a plain device on the NanoKVM (`/dev/hidg0`, 8-byte reports), so the sequence is turned into a
  small shell script and run there over SSH in one go, which keeps the timing on the device. It needs the
  SSH key, and the caller's web login is checked first. Key tokens: `Delete`, `KpDelete`, `Enter`, `Esc`,
  arrows, `Tab`, `Space`, `F1`-`F12`, letters, digits, `0xNN`, chords like `Ctrl+Alt+Delete`, repeats like
  `Downx3`, `wait:<ms>`. Screen checks are not available here. Checked on a real unit from the built image:
  `f f k e y wait:300 1 2 3 Shift+a zx3 0x1b` typed `ffkey123Azzzx` at a running machine's console login
  prompt (4.3 s including the login check and SSH), and `Backspacex14` erased it. A modifier alone (`Shift`)
  is not a key and is refused before anything is sent. A whole boot macro into a firmware menu has not been
  played yet.

## Settings

| Variable | Default | Meaning |
|---|---|---|
| `--remote-bmc` | | NanoKVM address. Without a scheme the provider starts with HTTP and, when the device redirects to HTTPS (HTTPS turned on in its settings), follows and remembers that for this device. Give `https://...` to start there |
| Basic Auth | | NanoKVM web user and password |
| `POWER_BACKEND` | `atx` | `atx` (button and LED), `pdu` (UniFi outlet only), `none` |
| `PDU_FALLBACK` | off | With `atx`: cut the PDU outlet if a forced-off press fails. Needs `UNIFI_URL`, `UNIFI_API_KEY`, `PDU`, `PDU_OUTLET` |
| `SHORT_PRESS_MS`, `FORCE_OFF_PRESS_MS` | 800, 8000 | Button press lengths |
| `RESTART_METHOD` | `powercycle` | or `reset` |
| `RESTART_OFF_SECONDS` | 3 | Pause between off and on |
| `POWER_WAIT_SECONDS` | 30 (20 for off) | How long to wait for the LED |
| `MEDIA_MODE` | `ssh` | `ssh`, `rsync`, `api` |
| `BOOT_ONCE_STRATEGY`, `BOOT_MACRO` | `passive`, `default` | `macro` plays the named key macro after the next power-on |
| `NANOKVM_KEY_HOLD_MS`, `NANOKVM_KEY_GAP_MS` | 50, 50 | How long a key is held, and the pause after it |
| `NANOKVM_HID_DEV` | `/dev/hidg0` | The keyboard device on the NanoKVM |
| `BOOT_MACRO_TIMEOUT` | 120 | Seconds allowed for the key macro (a write to the keyboard waits while the machine is off) |
| podman secret `fakefish_ssh_key` or `FAKEFISH_SSH_KEY` | | Private key for `root@<nanokvm>` (ISO copy and key macros) |
| `MEDIA_CDROM` | `true` | `false` presents a USB disk instead of a CD-ROM |
| `MEDIA_REFRESH` | off | Copy the ISO again even if it is already there |
| `MEDIA_REMOVE_ON_EJECT` | off | Delete the ISO from the NanoKVM on eject |
| `NANOKVM_VIRTUAL_DISK` | `auto` | `auto`: the NanoKVM's Virtual Disk function is turned on to mount, and eject turns it off again. Left on without an image it hands the host the NanoKVM's data partition (I/O errors on the host, `/data` read-only on the NanoKVM, so no ISO can be copied). Switching it re-enumerates the NanoKVM's USB devices on the host. `manual` never switches it: turn it on in the NanoKVM's settings first |
| `MEDIA_CACHE_DIR` | `/tmp/fakefish/cache` | Scratch space for `rsync` mode; mount a volume here |
| `NANOKVM_IMAGE_DIR` | `/data` | Where ISOs live on the device |
| `NANOKVM_TIMEOUT` | 30 | Seconds per API call |
| `NANOKVM_DENY_SECONDS` | 120 | How long rejected credentials are held back |

## JetKVM DC power module on the NanoKVM

A JetKVM DC power module can be wired to the NanoKVM's UART1 (`/dev/ttyS1`, 3.3 V, 115200 8N1) and switched from
the NanoKVM's web interface. FakeFish does not use it yet.

| NanoKVM UART1 | Module, RJ12 (JetKVM's pin numbers) |
|---|---|
| GND | 1 |
| RX | 2 |
| TX | 3 |
| leave open | 4, 5, 6 (pin 6 is a 5 V supply) |

A cable can reverse the order: find GND and 5 V with a meter first. The module takes 9-20 V and 5 A at most.

```sh
make dc-install NANOKVM=root@192.0.2.10
ssh root@192.0.2.10 /etc/kvm/dc/dcctl restore last    # a new module stays off after a power loss
```

The scripts are then in the **Scripts** menu of the web interface. Run them in the foreground to see the result.

| Script | `dcctl` | What it does |
|---|---|---|
| `dc-status.sh` | `status` | Output, volts, amps, watts, and what happens after a power loss |
| `dc-on.sh` | `on` | Output on |
| `dc-off.sh` | `off` | Output off; **refuses** while the computer looks like it is running |
| `dc-cycle.sh` | `cycle` | Off, 10 s, on; refuses in the same way |
| `dc-force-off.sh` | `force-off` | Output off regardless, like pulling the plug |

- "Running" means a draw above `DC_RUNNING_WATTS` (6). One mini PC drew 2.4 W in standby and 15 W idle at a desktop;
  check yours with `dc-status.sh`. A sleeping computer can be under the limit and would lose its session.
- `on` only gives the computer power. It starts by itself only if its firmware is set to power on after a power loss.
- Each change is confirmed from the module's status lines, and commands wait for each other.
- Settings go in `/etc/kvm/dc/dcctl.conf`, one `NAME=value` a line: `DC_PORT`, `DC_RUNNING_WATTS`, `DC_CYCLE_SECONDS`.

## API used

| Call | Purpose | Source |
|---|---|---|
| `POST /api/auth/login` | Session token (cookie `nano-kvm-token`, or `data.token` on older firmware) | working client |
| `GET /api/vm/gpio` | `pwr`: the power LED | working client |
| `POST /api/vm/gpio {type, duration}` | Press `power` or `reset` | working client |
| `GET /api/storage/image`, `.../mounted` | List ISOs, show the mounted one | confirmed on a device |
| `POST /api/storage/image/mount {file, cdrom}` | Mount; empty `file` unmounts | upstream source, untried |
| `POST /api/storage/image/delete {file}` | Delete an ISO | upstream source, untried |
| `POST /api/download/image`, `GET .../status` | Device-side download (`MEDIA_MODE=api`) | status confirmed; starting a download untried |

## Shared with the other providers

Everything the providers have in common is described once, in [the shared core's page](https://github.com/nr3v0/fakefish-ipmi/blob/main/docs/core.md):
[settings](https://github.com/nr3v0/fakefish-ipmi/blob/main/docs/core.md#settings), [who may do what](https://github.com/nr3v0/fakefish-ipmi/blob/main/docs/core.md#who-may-do-what), the [UniFi PDU outlet](https://github.com/nr3v0/fakefish-ipmi/blob/main/docs/core.md#unifi-pdu-outlet-power_backendpdu),
[boot once from CD](https://github.com/nr3v0/fakefish-ipmi/blob/main/docs/core.md#boot-once-from-cd) with key tokens and screen checks, [media state](https://github.com/nr3v0/fakefish-ipmi/blob/main/docs/core.md#media-state),
[running it](https://github.com/nr3v0/fakefish-ipmi/blob/main/docs/core.md#running-it) (`make run`, Quadlet units) and [versions and releases](https://github.com/nr3v0/fakefish-ipmi/blob/main/docs/core.md#versions-and-releases).

What is particular to this provider:

- **Power:** `POWER_BACKEND` is `atx` (default: power button and LED), `pdu` or `none`; `PDU_FALLBACK=true` adds the
  outlet as a second way to force power off.
- **Caller check** (before a PDU switch, and before keys go out over SSH): `GET /api/vm/gpio` with the caller's web login.
- **SSH key:** needed for `MEDIA_MODE=ssh` / `rsync` and for key macros. The Quadlet template names the podman secret
  `fakefish_ssh_key`; delete that line to run without one (`MEDIA_MODE=api`).
- **Screen checks:** none yet.
