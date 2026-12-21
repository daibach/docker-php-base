# syntax=docker/dockerfile:1
# cedyrn/php-parent:<version>
# PHP-FPM behind Apache, with cron via supercronic. The command selects the
# roles to run (web, cron, or both); any other command is run directly.
ARG PHP_VERSION

FROM php:${PHP_VERSION}-fpm

ARG TARGETARCH

# renovate: datasource=github-releases depName=just-containers/s6-overlay extractVersion=^v(?<version>.+)$
ARG S6_OVERLAY_VERSION=3.2.3.2
ARG S6_OVERLAY_NOARCH_SHA256=5379750ed30a84bbd2e2dd74847ba6b5bd29cd0b2e3ea2ec58049b57eb2eda12
ARG S6_OVERLAY_X86_64_SHA256=e6befcc96a437a3831386ecfc51808c5d3e939dc5fe3c02ae9284599e8aa2408
ARG S6_OVERLAY_AARCH64_SHA256=b17f17a82e7a515c682a91edaf2ffdabb73f891981b6c1fd712115693a2f8b4c

# renovate: datasource=github-releases depName=aptible/supercronic extractVersion=^v(?<version>.+)$
ARG SUPERCRONIC_VERSION=0.2.52
ARG SUPERCRONIC_AMD64_SHA256=e618162b8c48b42027460defcfebf68349011c99c65e263a9965623a035be48f
ARG SUPERCRONIC_ARM64_SHA256=24b5a952bd025cb4d49f900b9c68e3d7c525e155296b08457cb9bc6514be2a1d

COPY --from=mlocati/php-extension-installer:2.13.4 /usr/bin/install-php-extensions /usr/local/bin/
COPY --from=composer:2.11.4 /usr/bin/composer /usr/local/bin/composer

# s6-overlay (process supervision) and supercronic (cron)
RUN set -eux; \
    case "$TARGETARCH" in \
      amd64) s6_arch=x86_64; s6_sha="$S6_OVERLAY_X86_64_SHA256"; cron_sha="$SUPERCRONIC_AMD64_SHA256" ;; \
      arm64) s6_arch=aarch64; s6_sha="$S6_OVERLAY_AARCH64_SHA256"; cron_sha="$SUPERCRONIC_ARM64_SHA256" ;; \
      *) echo "Unsupported architecture: $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    s6_url="https://github.com/just-containers/s6-overlay/releases/download/v${S6_OVERLAY_VERSION}"; \
    curl -fsSLo /tmp/s6-noarch.tar.xz "$s6_url/s6-overlay-noarch.tar.xz"; \
    curl -fsSLo /tmp/s6-arch.tar.xz "$s6_url/s6-overlay-${s6_arch}.tar.xz"; \
    echo "$S6_OVERLAY_NOARCH_SHA256  /tmp/s6-noarch.tar.xz" | sha256sum -c -; \
    echo "$s6_sha  /tmp/s6-arch.tar.xz" | sha256sum -c -; \
    tar -C / -Jxpf /tmp/s6-noarch.tar.xz; \
    tar -C / -Jxpf /tmp/s6-arch.tar.xz; \
    curl -fsSLo /usr/local/bin/supercronic \
      "https://github.com/aptible/supercronic/releases/download/v${SUPERCRONIC_VERSION}/supercronic-linux-${TARGETARCH}"; \
    echo "$cron_sha  /usr/local/bin/supercronic" | sha256sum -c -; \
    chmod +x /usr/local/bin/supercronic; \
    rm -f /tmp/s6-*.tar.xz

# Debian security updates (without waiting for the upstream image to be
# rebuilt), Apache, tools and PHP extensions
RUN set -eux; \
    apt-get update; \
    DEBIAN_FRONTEND=noninteractive apt-get upgrade -y; \
    apt-get install -y --no-install-recommends apache2 git unzip zip; \
    rm -rf /var/lib/apt/lists/*; \
    install-php-extensions pdo_mysql mysqli intl zip gd opcache apcu; \
    mv "$PHP_INI_DIR/php.ini-production" "$PHP_INI_DIR/php.ini"; \
    rm -f /var/www/html/index.html; \
    ln -sfT /dev/stderr /var/log/apache2/error.log; \
    ln -sfT /dev/stdout /var/log/apache2/access.log; \
    ln -sfT /dev/stdout /var/log/apache2/other_vhosts_access.log; \
    mkdir -p /etc/supercronic /docker-entrypoint.d

# The Amazon RDS certificate authorities, as one file for database clients to
# pass as their CA (CodeIgniter's encrypt['ssl_ca'], mysqli's ssl_set(), or the
# MariaDB client's ssl-ca). PHP's MySQL driver only checks the server's
# certificate when it is given a CA, so the system trust store wouldn't help it,
# and the CAs are left out of that store so that other TLS (curl, composer,
# outbound APIs) doesn't trust them. Not pinned by hash: AWS adds CAs to the
# bundle and the weekly rebuild should pick them up. The checks below catch a
# wrong or broken download; they don't prove the file came from AWS.
RUN set -eux; \
    bundle=/usr/local/share/rds-global-bundle.pem; \
    curl -fsSLo "$bundle" https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem; \
    count=$(grep -c 'BEGIN CERTIFICATE' "$bundle"); \
    test "$count" -gt 10; \
    split=$(mktemp -d); \
    awk -v dir="$split" '/BEGIN CERTIFICATE/ { n++; f = sprintf("%s/%03d.pem", dir, n) } \
         f { print > f } \
         /END CERTIFICATE/ { close(f); f = "" }' "$bundle"; \
    test "$(ls "$split" | wc -l)" -eq "$count"; \
    for crt in "$split"/*.pem; do \
      openssl x509 -noout -subject -nameopt RFC2253 -in "$crt" \
        | grep -q 'OU=Amazon RDS,O=Amazon Web Services\\, Inc\.,' \
        || { echo "not an Amazon RDS CA: $crt" >&2; exit 1; }; \
    done; \
    rm -rf "$split"; \
    chmod 644 "$bundle"

ENV APACHE_DOCUMENT_ROOT=/var/www/html \
    CRONTAB=/etc/supercronic/crontab \
    PHP_MEMORY_LIMIT=128M \
    PHP_UPLOAD_MAX_FILESIZE=2M \
    PHP_POST_MAX_SIZE=8M \
    PHP_MAX_EXECUTION_TIME=30 \
    PHP_OPCACHE_MEMORY=128 \
    PHP_OPCACHE_VALIDATE_TIMESTAMPS=0 \
    PHP_APCU_MEMORY=32M \
    PHP_FPM_PM=ondemand \
    PHP_FPM_MAX_CHILDREN=10 \
    PHP_FPM_START_SERVERS=2 \
    PHP_FPM_MIN_SPARE_SERVERS=1 \
    PHP_FPM_MAX_SPARE_SERVERS=3 \
    PHP_FPM_PROCESS_IDLE_TIMEOUT=10s \
    PHP_FPM_MAX_REQUESTS=500 \
    PHP_FPM_SLOWLOG_TIMEOUT=0 \
    S6_BEHAVIOUR_IF_STAGE2_FAILS=2 \
    S6_CMD_WAIT_FOR_SERVICES_MAXTIME=0 \
    S6_SERVICES_GRACETIME=25000 \
    S6_KILL_GRACETIME=3000 \
    S6_VERBOSITY=1

COPY rootfs/ /

RUN set -eux; \
    a2dismod -f mpm_prefork 2>/dev/null || true; \
    a2enmod mpm_event proxy_fcgi setenvif headers rewrite; \
    a2disconf security other-vhosts-access-log; \
    a2enconf php-parent; \
    a2dissite 000-default; \
    a2ensite app; \
    apache2ctl -t

# Describes this build, for apps to report (e.g. in a health check endpoint).
# Last, so a new build date doesn't invalidate the cache of earlier layers.
# Debian packages are listed with their package version (which changes for
# security fixes) and the upstream version (2.4.65-1~deb13u1 -> 2.4.65).
ARG BUILD_DATE
ARG BUILD_REVISION
ARG BUILD_URL
ARG BUILD_TAGS
RUN set -eux; \
    mkdir -p /etc/php-parent; \
    deb_version() { \
      dpkg-query -W -f='${db:Status-Abbrev} ${source:Package} ${Version}\n' \
        | awk -v src="$1" '$1 == "ii" && $2 == src { print $3; exit }'; \
    }; \
    APACHE_PACKAGE="$(deb_version apache2)"; \
    OPENSSL_PACKAGE="$(deb_version openssl)"; \
    COMPOSER_VERSION="$(COMPOSER_ALLOW_SUPERUSER=1 composer --version --no-ansi 2>/dev/null \
      | sed -n 's/^Composer version \([^ ]*\).*/\1/p')"; \
    for v in "$APACHE_PACKAGE" "$OPENSSL_PACKAGE" "$COMPOSER_VERSION" "$S6_OVERLAY_VERSION" "$SUPERCRONIC_VERSION"; do \
      [ -n "$v" ] || { echo "Missing component version" >&2; exit 1; }; \
    done; \
    export APACHE_PACKAGE OPENSSL_PACKAGE COMPOSER_VERSION; \
    BUILD_DATE="${BUILD_DATE:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}" php -r ' \
      $upstream = fn ($package) => preg_replace("/^\d+:|-[^-]*$/", "", $package); \
      echo json_encode([ \
        "image" => "cedyrn/php-parent", \
        "tags" => array_values(array_filter(explode(",", (string) getenv("BUILD_TAGS")))), \
        "php_version" => PHP_VERSION, \
        "debian_version" => trim(file_get_contents("/etc/debian_version")), \
        "components" => [ \
          "apache" => ["version" => $upstream(getenv("APACHE_PACKAGE")), "package" => getenv("APACHE_PACKAGE")], \
          "openssl" => ["version" => $upstream(getenv("OPENSSL_PACKAGE")), "package" => getenv("OPENSSL_PACKAGE")], \
          "composer" => ["version" => getenv("COMPOSER_VERSION")], \
          "s6-overlay" => ["version" => getenv("S6_OVERLAY_VERSION")], \
          "supercronic" => ["version" => getenv("SUPERCRONIC_VERSION")], \
        ], \
        "architecture" => getenv("TARGETARCH"), \
        "built_at" => getenv("BUILD_DATE"), \
        "source_revision" => getenv("BUILD_REVISION") ?: null, \
        "build_url" => getenv("BUILD_URL") ?: null, \
      ], JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES), "\n";' > /etc/php-parent/build.json; \
    cat /etc/php-parent/build.json

EXPOSE 80
# The official FPM image stops with SIGQUIT; s6-overlay and commands expect SIGTERM
STOPSIGNAL SIGTERM
HEALTHCHECK --interval=30s --timeout=10s --start-period=15s CMD ["healthcheck"]

ENTRYPOINT ["docker-entrypoint"]
CMD ["web"]
