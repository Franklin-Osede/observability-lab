# syntax=docker/dockerfile:1
# incident-workload image (SPEC-002 T8): static Go binary on distroless,
# non-root, linux/arm64. Built locally and imported into node01's containerd;
# no registry is involved. Base images are pinned by digest.
ARG GO_IMAGE=golang:1.26.5@sha256:705e964a93a2fd2e75c7d59bb7d781b57e30f12293ffde5175c69229e18fb678
ARG RUNTIME_IMAGE=gcr.io/distroless/static-debian12:nonroot@sha256:afa5c872c891853ca7fcf1f12c3edb23f7eeef36189728842dd51042ff57f7ab

FROM ${GO_IMAGE} AS build
ARG TARGETOS=linux
ARG TARGETARCH=arm64
ARG VERSION=dev
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY *.go ./
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH \
    go build -trimpath -ldflags "-s -w -X main.version=${VERSION}" -o /out/incident-workload .

FROM ${RUNTIME_IMAGE}
COPY --from=build /out/incident-workload /incident-workload
USER 65532:65532
EXPOSE 8080
ENTRYPOINT ["/incident-workload"]
