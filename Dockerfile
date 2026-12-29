# SPDX-License-Identifier: GPL-3.0-only
# OpenRemote original portions only. Copyright (c) 2026 pepedd864.
# See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
# Third-party materials retain their own licenses. See THIRD_PARTY.md.

FROM golang:1.26-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
ARG OPENREMOTE_VERSION=""
COPY cmd ./cmd
COPY internal ./internal
COPY apps/openremote/pubspec.yaml ./apps/openremote/pubspec.yaml
RUN ver="${OPENREMOTE_VERSION:-$(awk '/^version:/{split($2,v,"+"); print v[1]}' apps/openremote/pubspec.yaml)}" && \
    CGO_ENABLED=0 go build -trimpath -ldflags="-s -w -X main.buildVersion=${ver}" -o /open-remote ./cmd/open-remote
FROM alpine:3.23
RUN apk add --no-cache ca-certificates
RUN install -d -m 0700 -o 65532 -g 65532 /var/lib/open-remote/accounts
COPY --from=build /open-remote /usr/local/bin/open-remote
USER 65532:65532
ENTRYPOINT ["/usr/local/bin/open-remote"]
