FROM golang:1.27.4-alpine AS build
WORKDIR /src
COPY go.mod go.sum main.go ./
RUN go mod download && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /exporter . \
    && go list -m github.com/prometheus/client_golang > /client_golang.txt

FROM scratch
COPY --from=build /exporter /exporter
COPY --from=build /client_golang.txt /client_golang.txt
EXPOSE 8080
ENTRYPOINT ["/exporter"]
