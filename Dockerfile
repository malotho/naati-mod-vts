# syntax=docker/dockerfile:1
# Copyright 2026 The naati-mod-vts Authors
# SPDX-License-Identifier: Apache-2.0
# Multi-stage drop-in NGINX + VTS replacement image (naati compiled with naati-mod-vts).

FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS builder

ARG NAATI_REPO=https://github.com/malotho/naati.git
ARG NAATI_REF=c9f3add7d56c6e10fde56bede75e8c7ee60870f9

RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential \
      ca-certificates \
      cmake \
      git \
      libcrypt-dev \
      libpcre2-dev \
      libssl-dev \
      ninja-build \
      zlib1g-dev \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /src/naati
RUN git init \
    && git remote add origin "${NAATI_REPO}" \
    && git fetch --depth 1 origin "${NAATI_REF}" \
    && git checkout FETCH_HEAD \
    && tools/build-goose.sh

COPY naati-module.conf /mod-vts/naati-module.conf
COPY src/ /mod-vts/src/

RUN rm -f src/core/build_conf.goose && \
    make naati \
      ADD_MODULES=/mod-vts \
      PREFIX=/etc/nginx \
      CONF_PATH=/etc/nginx/nginx.conf \
      ERROR_LOG_PATH=/var/log/nginx/error.log \
      HTTP_LOG_PATH=/var/log/nginx/access.log \
      PID_PATH=/run/nginx.pid \
      CLIENT_BODY_TEMP_PATH=/var/cache/nginx/client_temp \
      PROXY_TEMP_PATH=/var/cache/nginx/proxy_temp \
      FASTCGI_TEMP_PATH=/var/cache/nginx/fastcgi_temp \
      UWSGI_TEMP_PATH=/var/cache/nginx/uwsgi_temp \
      SCGI_TEMP_PATH=/var/cache/nginx/scgi_temp \
      NGX_USER=nginx \
      NGX_GROUP=nginx

FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS runtime

LABEL org.opencontainers.image.title="naati-mod-vts" \
      org.opencontainers.image.description="naati drop-in NGINX replacement compiled with pure-Goose naati-mod-vts" \
      org.opencontainers.image.url="https://github.com/malotho/naati-mod-vts" \
      org.opencontainers.image.source="https://github.com/malotho/naati-mod-vts" \
      org.opencontainers.image.vendor="The naati-mod-vts Authors" \
      org.opencontainers.image.licenses="Apache-2.0"

RUN DEBIAN_FRONTEND=noninteractive apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y --no-install-recommends \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      gettext-base \
      libcrypt1 \
      libpcre2-8-0 \
      libssl3t64 \
      zlib1g \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --system --gid 101 nginx \
    && useradd --system --gid nginx --no-create-home --home /nonexistent --shell /bin/false --uid 101 nginx \
    && mkdir -p \
      /etc/nginx/conf.d \
      /etc/nginx/templates \
      /usr/share/nginx/html \
      /var/cache/nginx/client_temp \
      /var/cache/nginx/proxy_temp \
      /var/cache/nginx/fastcgi_temp \
      /var/cache/nginx/uwsgi_temp \
      /var/cache/nginx/scgi_temp \
      /var/cache/nginx/vts_cache \
      /var/lib/naati-vts \
      /var/log/nginx \
      /docker-entrypoint.d \
    && ln -sf /dev/stdout /var/log/nginx/access.log \
    && ln -sf /dev/stderr /var/log/nginx/error.log \
    && chown -R nginx:nginx /var/cache/nginx /var/lib/naati-vts

COPY --from=builder /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
ENV SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
COPY --from=builder /src/naati/build/sbin/naati /usr/sbin/naati
RUN ln -sf /usr/sbin/naati /usr/sbin/nginx

COPY --from=builder /src/naati/LICENSE /src/naati/NOTICE /src/naati/THIRD_PARTY_LICENSES.md /usr/share/licenses/naati/
COPY LICENSE /usr/share/licenses/naati-mod-vts/LICENSE

COPY --from=builder --chmod=0644 /src/naati/docker/mime.types /etc/nginx/mime.types
COPY --from=builder --chmod=0644 /src/naati/docker/fastcgi_params /etc/nginx/fastcgi_params
COPY --from=builder --chmod=0644 /src/naati/docker/fastcgi.conf /etc/nginx/fastcgi.conf
COPY --from=builder --chmod=0644 /src/naati/docker/uwsgi_params /etc/nginx/uwsgi_params
COPY --from=builder --chmod=0644 /src/naati/docker/scgi_params /etc/nginx/scgi_params
COPY --from=builder --chmod=0644 /src/naati/docker/index.html /usr/share/nginx/html/index.html
COPY --from=builder --chmod=0755 /src/naati/docker/docker-entrypoint.sh /docker-entrypoint.sh
COPY --from=builder --chmod=0755 /src/naati/docker/20-envsubst-on-templates.sh /docker-entrypoint.d/20-envsubst-on-templates.sh
COPY --from=builder --chmod=0755 /src/naati/docker/30-tune-worker-processes.sh /docker-entrypoint.d/30-tune-worker-processes.sh

COPY --chmod=0644 docker/nginx.conf /etc/nginx/nginx.conf
COPY --chmod=0644 docker/default.conf /etc/nginx/conf.d/default.conf
COPY --chmod=0644 docker/status.conf /etc/nginx/conf.d/status.conf

EXPOSE 80 8081
STOPSIGNAL SIGQUIT

HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
  CMD ["sh", "-c", "if [ -s /run/nginx.pid ]; then read -r pid < /run/nginx.pid && kill -0 \"$pid\"; else grep -qaE '(naati|nginx)' /proc/1/cmdline; fi"]

ENTRYPOINT ["/docker-entrypoint.sh"]
CMD ["naati", "-g", "daemon off;"]
