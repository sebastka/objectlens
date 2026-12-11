# syntax=docker/dockerfile:1.29.0@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183
#
# Multi-stage build on Docker Hardened Images (pulling from dhi.io needs `docker login dhi.io`
# with a Docker Hub account):
#   build      dev image (npm, root): installs all dependencies and builds the UI
#   prod-deps  dev image: production dependencies only
#   kopia      the official kopia image, only for its static binary (read-only kopia browsing)
#   kopia-bin  just that binary: `npm run kopia:bin` exports it for the tests (CI and local)
#   runtime    hardened image (non-root uid 1000, no shell, no package manager)
#
# Both build stages run on the builder's native platform (--platform=$BUILDPLATFORM): their
# output is architecture independent (built assets, pure-JS dependencies), so the arm64 and
# amd64 images are produced without emulation. Typecheck, lint and tests run in CI, not here.
#
#   docker build -t objectlens .        (or: npm run docker:build)
#   docker run --rm -p 127.0.0.1:3000:3000 --env-file .env --read-only --tmpfs /tmp objectlens
#
# kopia needs a writable directory for its configuration and cache (KOPIA_DIR, /tmp here): with
# a read-only root filesystem, give it a tmpfs or a volume.
#
# ObjectLens has no login: publish the port on 127.0.0.1 only (see README).
# Images are pinned by digest (multi-arch index); Dependabot keeps them up to date, except the
# BuildKit frontend on the first line (Dependabot ignores the syntax directive): bump it by hand.

FROM --platform=$BUILDPLATFORM dhi.io/node:26-alpine-dev@sha256:e6dc88b47aa160ead48c1c0cf4975a03bc7b83dd38ca443603c9fd17f28f3d86 AS build
WORKDIR /src
COPY package.json package-lock.json ./
RUN --mount=type=cache,target=/root/.npm npm ci --no-audit --no-fund
COPY tsconfig.json tsconfig.server.json tsconfig.web.json vite.config.ts ./
COPY src ./src
RUN npm run build

FROM --platform=$BUILDPLATFORM dhi.io/node:26-alpine-dev@sha256:e6dc88b47aa160ead48c1c0cf4975a03bc7b83dd38ca443603c9fd17f28f3d86 AS prod-deps
WORKDIR /src
COPY package.json package-lock.json ./
RUN --mount=type=cache,target=/root/.npm npm ci --omit=dev --ignore-scripts --no-audit --no-fund

# kopia is a static Go binary: it runs on the Alpine runtime as is. Its version is pinned here
# only; Dependabot keeps it current.
FROM kopia/kopia:0.23.1@sha256:89fd95ee2942880ca00eae964266958a394421ddbdf69bca62e38afc55f5900e AS kopia

FROM scratch AS kopia-bin
COPY --from=kopia /usr/bin/kopia /kopia

FROM dhi.io/node:26-alpine@sha256:0602b71a3821bebcf3b4e621a977b970275eaf9f455ae25229ee18c95c33d975 AS runtime
ARG REVISION=unknown
LABEL org.opencontainers.image.title="objectlens" \
      org.opencontainers.image.description="Web file explorer for S3-compatible object storage" \
      org.opencontainers.image.source="https://github.com/sebastka/objectlens" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.revision="${REVISION}"

# 0.0.0.0 inside the container; the host decides who can reach it (-p 127.0.0.1:3000:3000).
ENV NODE_ENV=production \
    LISTEN_HOST=0.0.0.0 \
    KOPIA_BIN=/usr/local/bin/kopia \
    KOPIA_DIR=/tmp/objectlens-kopia \
    PORT=3000

# Same /app layout as the release archive (scripts/bundle.sh). Everything is owned by root
# and world-readable, so the app user (1000) cannot modify it: a read-only root filesystem works.
WORKDIR /app
COPY package.json ./
COPY --from=prod-deps /src/node_modules ./node_modules
COPY --from=build /src/dist ./dist
COPY src/server ./src/server
COPY src/shared ./src/shared
COPY --from=kopia /usr/bin/kopia /usr/local/bin/kopia

EXPOSE 3000

# No shell or curl in the image, so the probe is written in Node.
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD ["node", "-e", "fetch(`http://127.0.0.1:${process.env.PORT}/api/health`).then((r) => process.exit(r.ok ? 0 : 1), () => process.exit(1))"]

CMD ["node", "/app/src/server/index.ts"]
