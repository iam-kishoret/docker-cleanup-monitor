FROM alpine:3.18

RUN apk add --no-cache \
    docker-cli \
    bash \
    coreutils \
    curl \
    jq \
    msmtp \
    ca-certificates

RUN mkdir -p /app /var/log/docker-cleanup

COPY cleanup.sh /app/cleanup.sh
RUN chmod +x /app/cleanup.sh

ENTRYPOINT ["/app/cleanup.sh"]
