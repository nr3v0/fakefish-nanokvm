# FakeFish (NanoKVM) for ${NAME}. Rendered by `make render` from INSTANCES in .env; installed by `make install`.
[Unit]
Description=FakeFish NanoKVM for ${NAME} (NanoKVM ${DEVICE}, port ${PORT})
Wants=network-online.target
After=network-online.target

[Container]
Image=${IMAGE}:${TAG}
Pull=${PULL}
# With a registry image, uncomment to let podman-auto-update.timer follow the tag:
#AutoUpdate=registry
ContainerName=fakefish-${NAME}
# FakeFish listens on 9000 inside the container.
PublishPort=${PORT}:9000
# Settings for this machine (see quadlet/instance.env.example).
EnvironmentFile=%h/.config/fakefish/fakefish-${NAME}.env
# Lock folder shared by the instances on this host: one media change per device, one switch per PDU.
Volume=%t/fakefish-locks:/run/fakefish-locks:z,U
Environment=FAKEFISH_LOCK_DIR=/run/fakefish-locks
# SSH key authorised as root on the NanoKVM: needed for MEDIA_MODE=ssh / rsync and for key macros.
# Delete this line to run without one (MEDIA_MODE=api).
Secret=fakefish_ssh_key,type=mount,uid=1024,gid=1024,mode=400
# Only for a UniFi PDU outlet (POWER_BACKEND=pdu or PDU_FALLBACK): the API key, never built into an image.
#Secret=unifi_api_key,type=env,target=UNIFI_API_KEY
Exec=--remote-bmc ${DEVICE}

[Service]
ExecStartPre=/usr/bin/mkdir -p %t/fakefish-locks
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
