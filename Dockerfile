FROM alpine:3.20

RUN apk add --no-cache ca-certificates curl jq

COPY cloudflare.sh /usr/local/bin/cloudflare.sh
COPY entrypoint.sh /usr/local/bin/entrypoint.sh

RUN chmod +x /usr/local/bin/cloudflare.sh /usr/local/bin/entrypoint.sh \
    && mkdir -p /data

VOLUME ["/data"]
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
