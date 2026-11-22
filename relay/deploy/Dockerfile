# Build from the relay directory:
#   docker build -f deploy/Dockerfile -t bnote-relay .
FROM golang:1.24-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build \
    -trimpath -ldflags="-s -w" -o /out/bnote-relay ./cmd/bnote-relay

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /out/bnote-relay /bnote-relay
USER nonroot:nonroot
EXPOSE 8095
ENTRYPOINT ["/bnote-relay", "-addr", "0.0.0.0:8095"]
