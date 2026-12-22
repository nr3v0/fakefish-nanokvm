# Changelog

Semantic versioning: MAJOR for a change an existing deployment has to follow, MINOR for something new, PATCH
for a fix. The number is in `VERSION`.

## Unreleased

### Added
- `dc-module/`: `dcctl` and scripts for the NanoKVM's web interface (Scripts menu) that control a JetKVM DC
  power module on the NanoKVM's serial port. `make dc-install` copies them to a NanoKVM. The image does not
  change: there is no `POWER_BACKEND` for the module yet.

## 0.2.2 (2026-12-08)

### Security
- From the core: `unifi-pdu` is built with Go 1.27.

## 0.2.1 (2026-12-08)

### Added
- From the core: `unifi-pdu` honours `TLS_PIN=auto` for the UniFi controller.

## 0.2.0 (2026-12-08)

### Added
- A NanoKVM that redirects HTTP to HTTPS (HTTPS turned on in its settings) is followed, and remembered.
  Before, the redirect was read as a rejected login (401 to the caller).
- `TLS_PIN=auto` (the core's trust on first use) applies to the NanoKVM API and to ISO downloads.
- `.github/workflows/test.yml`: the tests run on every pull request and on pushes to `main`.
- `VERSION`, the image label `org.opencontainers.image.version`, `PLATFORM=` for other architectures.

### Changed
- A UniFi PDU outlet is only switched for a caller the device itself accepts; a rejected login is a 401 and
  switches nothing. `PDU_ALLOW_UNVERIFIED=true` restores the old behaviour for a device that does not answer.
- A boot macro that fails no longer makes the power action report a failure.
- `make run` / `make stop` (in `quadlet.mk`) replace the start and stop scripts; the containers are named
  `fakefish-run-<name>`. `.env` holds only `INSTANCES`; settings live in the per-machine env file.
- With `PDU_FALLBACK=true`, power-on no longer switches the outlet on before the NanoKVM has accepted the
  caller's login.
- Key names come from the core's table. The SSH helper and the entrypoint come from the core; `KVM_SSH_KEY`,
  `KVM_SSH_USER` and `KVM_SSH_BIN` are still read; the key is now installed as `/opt/fakefish/.ssh/id_fakefish`.

### Removed
- `examples/`, `nanokvm_scripts/docker-entrypoint.sh`.

## 0.1.0

Everything before version numbers were kept. Images of that time were published as `latest` only.
