# fakefish-nanokvm

FakeFish (Redfish shim) in front of a Sipeed NanoKVM. **No implementation exists yet**: no NanoKVM FakeFish scripts existed as of 2026-12-03. This file records what earlier work already established so
the provider can be written against it. 

## How the five units are set up (from the owner, 2026-12-03)

- All five are the **NanoKVM with the B board**, powered over **PoE** from a network port. They stay up when
  the host is off; cycling PoE restarts the KVM, never the host.
- The B board is wired to each box's **power button and power LED**. That gives `POWER_BACKEND=atx`:
  press the button, read the LED.
- Each host also sits on a **UniFi PDU outlet** , the hard cut when a forced-off
  press does not work.
- **Planned, not finished:** a JetKVM DC power module wired to the NanoKVM's serial port. When that exists
  it becomes a third backend for these units (a hard cut the NanoKVM itself controls). F-026.

## What exists elsewhere

- A working Go client (login, power state, power and reset button presses, with tests) in a companion
  dashboard project. The API facts below come from it.
- Today the agent ISO is copied with `scp` to `root@<nanokvm>:/data/` and mounted by hand in the web UI.
- The NanoKVM virtual USB disk logged I/O errors on one host when emulation was left on, so media must be
  detached after an install.

## API facts (confirmed by the dashboard driver)

- Plain HTTP unless TLS was turned on. `POST /api/auth/login {username, password}` where the password is
  AES-256-CBC encrypted in the CryptoJS/OpenSSL `Salted__` format with the fixed public passphrase
  `nanokvm-sipeed-2024`, base64, then URL-encoded. The session token comes back as cookie `nano-kvm-token`
  (older firmware: in the JSON body). Reply codes -4/-5 mean the account is locked after failed logins.
- `GET /api/vm/gpio` returns `{pwr: bool}` from the power LED. This is the only power-state source.
- `POST /api/vm/gpio {type: "power"|"reset", duration: ms}` presses a button. 800 ms is a short press, 8000 ms a forced off.
- The power button is a toggle. Always read the state first, or `On` shuts a running machine down.
- `GET /api/vm/info`, `GET /api/vm/hardware` identify the device.

## API to verify before coding (from the upstream NanoKVM server source, not yet tried here)

- `GET /api/storage/image` lists ISOs in `/data`; `POST /api/storage/image/mount {file, cdrom}` mounts one
  (empty `file` unmounts); `GET /api/storage/image/mounted`.
- `POST /api/download/image {file: <url>}` and `GET /api/download/image/status` let the device download an ISO
  itself, which would replace the `scp`.
- `POST /api/hid/paste` types text; raw key events go over the WebSocket `/api/ws`.

## Planned script contract

Same eight scripts as `fakefish-ipmi`: `status.sh`, `poweron.sh`, `poweroff.sh`,
`restart.sh`, `gracefulshutdown.sh`, `mountcd.sh`, `unmountcd.sh`, `bootfromcdonce.sh`, with the power
backend chosen per instance: `atx` (button and LED, the default for these five), `pdu` as fallback or
alternative, and later the serial-port DC module. Build it `FROM` the shared core like `../fakefish-pikvm`,
reusing `lib/fakefish-lib.sh` (boot-once, locks, PDU helper).
