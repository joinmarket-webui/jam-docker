FROM alpine:3.24.4@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf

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
