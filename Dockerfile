FROM alpine:latest

RUN apk upgrade --no-cache && \
    apk add --no-cache \
    bash \
    curl \
    jq \
    wireguard-tools \
    iputils \
    bc \
    dcron \
    tini \
    ca-certificates

WORKDIR /app

COPY *.sh ./
COPY ca ./ca

# Files checked out on Windows can have CRLF line endings
RUN sed -i 's/\r$//' *.sh && chmod +x *.sh

ENV REGIONS="uk" \
    UPDATE_INTERVAL="0 */12 * * *" \
    CONFIG_DIR="/configs" \
    DEBUG="0"

HEALTHCHECK --interval=5m --timeout=30s --start-period=2m --retries=3 \
  CMD test -f /app/startup_complete && pgrep crond > /dev/null || exit 1

VOLUME ["/configs", "/logs"]

ENTRYPOINT ["/sbin/tini", "--", "/app/docker-entrypoint.sh"]
