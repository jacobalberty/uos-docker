# UniFi OS Server for Docker.
#
# The base image is Ubiquiti's own `uosserver` image, extracted from their installer by
# .github/workflows/uosserver.yml and published as ghcr.io/<owner>/uosserver:<version>.
# The migration files from the installer (migration-assets.env) come from
# ghcr.io/<owner>/uosserver-assets:<version>, published by .github/workflows/assets.yml.
# This layer only adapts it to run under Docker; docker-entrypoint.sh hands over to Ubiquiti's
# own entrypoint.
# Both versions are required (uos-version.env, migration-assets.env). The `set-...` tags below do
# not exist: they keep the FROM lines valid and name the missing build arg when one is not passed.
ARG UOS_VERSION
ARG ASSETS_VERSION
ARG ASSETS_IMAGE=ghcr.io/jacobalberty/uosserver-assets
FROM ${ASSETS_IMAGE}:${ASSETS_VERSION:-set-ASSETS_VERSION} AS assets

FROM ghcr.io/jacobalberty/uosserver:${UOS_VERSION:-set-UOS_VERSION}

# Repeat the ARG: build args do not carry across FROM.
ARG UOS_VERSION

# What Ubiquiti's installer passes to the container (plus FIRMWARE_PLATFORM and UOS_UUID, which
# docker-entrypoint.sh works out at runtime), and our certificate defaults.
ENV container="docker" \
    APP_MODEL="UOSSERVER" \
    PRODUCT_NAME="UniFi OS Server" \
    APP_VERSION="${UOS_VERSION}" \
    CERTDIR="/unifi/cert" \
    CERTNAME="cert.pem" \
    CERT_PRIVATE_NAME="privkey.pem" \
    CERT_IS_CHAIN="false"

# systemd treats SIGRTMIN+3 as "shut down"
STOPSIGNAL SIGRTMIN+3

# There is no console in a container; the getty units only spin.
RUN systemctl mask getty.target getty@.service serial-getty@.service \
        console-getty.service container-getty@.service

# Debian 13 moved the old zone names (US/Central, ...) to tzdata-legacy. PostgreSQL refuses to
# start when its config, written by 5.x from TZ, still names one. Ubiquiti's dpkg hooks need a
# running journal, so set them aside for the install.
RUN mkdir /tmp/dpkg-hooks \
    && mv /etc/dpkg/dpkg.cfg.d/*-ubnt-dpkg-* /tmp/dpkg-hooks/ \
    && apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends tzdata-legacy \
    && mv /tmp/dpkg-hooks/* /etc/dpkg/dpkg.cfg.d/ \
    && rm -rf /tmp/dpkg-hooks /var/lib/apt/lists/*

COPY --from=assets /migrate60/ /usr/lib/uos-docker/migrate60/
COPY systemd/unifi.service.d/ /etc/systemd/system/unifi.service.d/
COPY systemd/system/ /etc/systemd/system/
COPY docker-entrypoint.sh /usr/local/sbin/uos-entrypoint
COPY import-cert.sh /usr/local/sbin/uos-import-cert
COPY migrate60-prestage.sh /usr/local/sbin/uos-migrate60-prestage
RUN chmod 0755 /usr/local/sbin/uos-entrypoint /usr/local/sbin/uos-import-cert \
        /usr/local/sbin/uos-migrate60-prestage \
    && systemctl enable uos-migrate60-prestage.service

ENTRYPOINT ["/usr/local/sbin/uos-entrypoint"]
