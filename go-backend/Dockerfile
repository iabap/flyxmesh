# Built from the repository root (the built-in status page theme comes from
# vite-frontend):  docker build -f go-backend/Dockerfile .
# Files sent to the build are listed in Dockerfile.dockerignore.

# The built-in status page theme, embedded in paneld (internal/statustheme).
FROM --platform=$BUILDPLATFORM node:22-alpine AS status-theme
WORKDIR /app
COPY vite-frontend/package.json vite-frontend/pnpm-lock.yaml vite-frontend/pnpm-workspace.yaml ./
RUN corepack enable pnpm && pnpm install --frozen-lockfile
COPY vite-frontend/ ./
RUN pnpm run build:status-theme

FROM --platform=$BUILDPLATFORM golang:1.25-bookworm AS builder
WORKDIR /src

COPY go-backend/go.mod go-backend/go.sum ./
RUN go mod download

COPY go-backend/ ./
COPY --from=status-theme /app/dist-status-theme/ ./internal/statustheme/builtin/dist/
ARG TARGETOS
ARG TARGETARCH
# owner/repo whose releases the panel installs nodes and upgrades from.
ARG GITHUB_REPO
RUN test -f internal/statustheme/builtin/dist/index.html
RUN CGO_ENABLED=0 GOOS=${TARGETOS:-linux} env ${TARGETARCH:+GOARCH=${TARGETARCH}} go build -ldflags="${GITHUB_REPO:+-X 'go-backend/internal/http/handler.githubRepo=${GITHUB_REPO}'}" -o /out/paneld ./cmd/paneld

FROM docker:27-cli AS dockercli

# Run the official sing-box checker as a separate process. Pin the two
# release architectures and verify the archive before extracting any files.
FROM --platform=$BUILDPLATFORM golang:1.25-bookworm AS routing-checker
ARG TARGETARCH
RUN set -eu; mkdir -p /out; \
    case "$TARGETARCH" in \
      amd64) sha=f75e976ec0159c7d4734708d66247303a3f5c923614aa37c5764bfd82e57b97a ;; \
      arm64) sha=281d1ac13395622b14c79db146403fdae6d16b1eb7ac421dfbc29e55a6e0d54a ;; \
      *) exit 0 ;; \
    esac; \
    dir="sing-box-1.14.7-linux-$TARGETARCH"; \
    curl -fsSL --retry 3 "https://github.com/SagerNet/sing-box/releases/download/v1.14.7/$dir.tar.gz" -o /tmp/checker.tar.gz; \
    echo "$sha  /tmp/checker.tar.gz" | sha256sum -c -; \
    tar -xzf /tmp/checker.tar.gz -C /out --strip-components=1 "$dir/sing-box" "$dir/LICENSE"; \
    chmod 755 /out/sing-box

FROM debian:bookworm-slim
WORKDIR /app
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates wget && rm -rf /var/lib/apt/lists/*
COPY --from=builder /out/paneld /app/paneld
COPY --from=routing-checker /out/ /opt/flyx/sing-box/
ENV PATH="/opt/flyx/sing-box:${PATH}"
COPY --from=dockercli /usr/local/bin/docker /usr/local/bin/docker
COPY --from=dockercli /usr/local/libexec/docker/cli-plugins/docker-compose /usr/local/libexec/docker/cli-plugins/docker-compose

ENV SERVER_ADDR=:6365
EXPOSE 6365
ENTRYPOINT ["/app/paneld"]
