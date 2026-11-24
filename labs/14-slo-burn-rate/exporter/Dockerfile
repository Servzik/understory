FROM golang:1.27.4-alpine AS build
WORKDIR /src
COPY main.go .
RUN go mod init demo-exporter && go get github.com/prometheus/client_golang@v1.25.0 && go mod tidy \
    && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /exporter . && go list -m github.com/prometheus/client_golang

FROM scratch
COPY --from=build /exporter /exporter
EXPOSE 8080
ENTRYPOINT ["/exporter"]
