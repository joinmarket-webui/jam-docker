FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e

# install build dependencies
RUN apk add --no-cache --update curl jq

COPY wait-for-bitcoind.sh /usr/local/bin/
RUN chmod +x /usr/local/bin/wait-for-bitcoind.sh

COPY wait-for-blocks.sh /usr/local/bin/
RUN chmod +x /usr/local/bin/wait-for-blocks.sh

COPY mine-blocks.sh /usr/local/bin/
RUN chmod +x /usr/local/bin/mine-blocks.sh

COPY entrypoint.sh /
RUN chmod +x /entrypoint.sh

ENTRYPOINT  [ "/entrypoint.sh" ]
