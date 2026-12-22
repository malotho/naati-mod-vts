# syntax=docker/dockerfile:1
# Copyright 2026 The naati-mod-vts Authors
# SPDX-License-Identifier: Apache-2.0
# Builds naati from upstream source with naati-mod-vts compiled in via ADD_MODULES.

FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS builder

ARG NAATI_REPO=https://github.com/malotho/naati.git
ARG NAATI_REF=main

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

RUN DEBIAN_FRONTEND=noninteractive apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y --no-install-recommends \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      libcrypt1 \
      libpcre2-8-0 \
      libssl3t64 \
      zlib1g \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --system --gid 101 nginx \
    && useradd --system --gid nginx --no-create-home --home /nonexistent --shell /bin/false --uid 101 nginx \
    && mkdir -p \
      /etc/nginx/conf.d \
      /var/cache/nginx/client_temp \
      /var/cache/nginx/proxy_temp \
      /var/cache/nginx/fastcgi_temp \
      /var/cache/nginx/uwsgi_temp \
      /var/cache/nginx/scgi_temp \
      /var/cache/nginx/vts_cache \
      /var/lib/naati-vts \
      /var/log/nginx \
    && ln -sf /dev/stdout /var/log/nginx/access.log \
    && ln -sf /dev/stderr /var/log/nginx/error.log \
    && chown -R nginx:nginx /var/cache/nginx /var/lib/naati-vts

COPY --from=builder /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
ENV SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
COPY --from=builder /src/naati/build/sbin/naati /usr/sbin/naati
RUN ln -sf /usr/sbin/naati /usr/sbin/nginx

EXPOSE 8080 8081
STOPSIGNAL SIGQUIT

CMD ["naati", "-g", "daemon off;"]
