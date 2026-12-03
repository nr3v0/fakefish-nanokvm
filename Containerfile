# FakeFish for Sipeed NanoKVM. Builds FROM the shared core (fakefish-ipmi: `make core`) and adds
# the scripts plus the tools they need: openssl (login encryption), ssh and rsync (ISO transfer).
ARG CORE_IMAGE=localhost/fakefish-core:latest
FROM ${CORE_IMAGE}
USER 0
RUN dnf -y install openssl openssh-clients rsync && dnf clean all && rm -rf /var/cache/dnf
COPY nanokvm_scripts/ /opt/fakefish/custom_scripts/
RUN mkdir -p /opt/fakefish/.ssh && chmod 700 /opt/fakefish/.ssh && \
    chmod 755 /opt/fakefish/custom_scripts/*.sh && chown -R 1024 /opt/fakefish
# A forced power-off holds the button for 8 s and a restart does that and powers on again.
ENV FAKEFISH_SCRIPT_TIMEOUT=180
USER 1024
ENTRYPOINT ["/opt/fakefish/custom_scripts/docker-entrypoint.sh"]
