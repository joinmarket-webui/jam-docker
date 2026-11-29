
# global arguments
ARG MAINTAINER='Jam https://github.com/joinmarket-webui'

ARG JAM_REPO=https://github.com/joinmarket-webui/jam
ARG JAM_REPO_REF=master

ARG SKIP_RELEASE_VERIFICATION=false

ARG NODE_IMAGE_VERSION=26.13.1-alpine3.24
ARG NODE_IMAGE_HASH=6bd9ab43c0ec0190ca7b2d193906cb8b7edf6e7f4afa43ddeccd6452710bffb5
ARG NODE_IMAGE=node:${NODE_IMAGE_VERSION}@sha256:${NODE_IMAGE_HASH}
ARG ALPINE_IMAGE_VERSION=3.24.4
ARG ALPINE_IMAGE_HASH=f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf
ARG ALPINE_IMAGE=alpine:${ALPINE_IMAGE_VERSION}@sha256:${ALPINE_IMAGE_HASH}
ARG NGINX_IMAGE_VERSION=1.31.10-alpine3.24-slim
ARG NGINX_IMAGE_HASH=c293b28729906d97fa5302fce3bd79bd27a3ea9a5d9604e21c6ff0ebf14549fc
ARG NGINX_IMAGE=nginx:${NGINX_IMAGE_VERSION}@sha256:${NGINX_IMAGE_HASH}

FROM ${NODE_IMAGE} AS node

FROM ${ALPINE_IMAGE} AS builder-base

COPY --from=node /usr/lib /usr/lib
COPY --from=node /usr/local/lib /usr/local/lib
COPY --from=node /usr/local/include /usr/local/include
COPY --from=node /usr/local/bin /usr/local/bin

COPY pubkeys/ /pubkeys

# install build dependencies
RUN apk add --no-cache --update git gnupg

# --- UI builder
FROM builder-base AS ui-builder
ARG SKIP_RELEASE_VERIFICATION
ARG JAM_REPO
ARG JAM_REPO_REF

WORKDIR /usr/src/jam

# Clone Jam repository and verify GPG signature
RUN git clone "${JAM_REPO}" . --depth=1 --branch "${JAM_REPO_REF}" \
    && if [ "${SKIP_RELEASE_VERIFICATION}" != "true" ]; then \
        echo "Importing GPG keys for Jam release verification..." \
        && find /pubkeys -type f -iname '*.asc' -exec gpg --import "{}" + \
        && if [ "$(git cat-file -t "refs/tags/${JAM_REPO_REF}" 2>/dev/null)" = "tag" ]; then \
            echo "Verifying GPG signature for tag: '${JAM_REPO_REF}'" \
            && git verify-tag "${JAM_REPO_REF}"; \
        else \
            echo "Ref '${JAM_REPO_REF}' is not an annotated tag; Trying to verify commit..." \
            && git verify-commit "$(git rev-parse --verify HEAD)"; \
        fi; \
    else \
        echo "Skipping GPG release verification (SKIP_RELEASE_VERIFICATION=true)"; \
    fi

RUN npm clean-install --no-fund --no-audit \
    && npm run build
# --- UI builder - end

# ---
FROM ${NGINX_IMAGE} AS runtime

# ---
FROM runtime
ARG MAINTAINER
ARG JAM_REPO_REF

LABEL maintainer="${MAINTAINER}"
LABEL ui-version="${JAM_REPO_REF}"

WORKDIR /

# Copy UI build artifacts from ui-builder
# Modern Jam (>=v2.0.0) uses Vite and outputs to dist/
# Legacy Jam (<v2.0.0) uses CRA and outputs to build/
RUN --mount=type=bind,from=ui-builder,source=/usr/src/jam,target=/tmp/jam \
    if [ -d /tmp/jam/dist ]; then \
        echo "Detected Vite build output (dist/)"; \
        cp --recursive /tmp/jam/dist /app; \
    elif [ -d /tmp/jam/build ]; then \
        echo "Detected CRA build output (build/)"; \
        cp --recursive /tmp/jam/build /app; \
    else \
        echo "ERROR: No UI build output found!"; \
        echo "Checked directories:"; \
        ls --all -l /tmp/jam/ || true; \
        exit 1; \
    fi

COPY nginx/snippets/proxy-params.conf /etc/nginx/snippets/proxy-params.conf
COPY nginx/snippets/security-headers.conf /etc/nginx/snippets/security-headers.conf
# each time nginx is started it will perform variable substition in all template
# files found in `/etc/nginx/templates/*.template`, and copy the results (without
# the `.template` suffix) into `/etc/nginx/conf.d/`.
COPY nginx/templates/default.conf.template /etc/nginx/templates/default.conf.template

# static response bodies of the jam-specific endpoints (see nginx config)
RUN mkdir -p /usr/share/jam \
    && echo '{ "features": { "logs": false } }' > /usr/share/jam/features.json

COPY --chmod=0755 jam-entrypoint.sh /

ENTRYPOINT  [ "/jam-entrypoint.sh" ]

EXPOSE 80

HEALTHCHECK --interval=30s --timeout=10s --start-period=30s --start-interval=5s --retries=3 \
    CMD wget --quiet --output-document /dev/null http://127.0.0.1:80/jam/api/v0/health || exit 1

# the default parameters to ENTRYPOINT (unless overruled on the command line)
CMD ["nginx", "-g", "daemon off;"]
