FROM golang:1.27.4-alpine AS build
WORKDIR /src
COPY go.mod main.go ./
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /svc .

FROM scratch
COPY --from=build /svc /svc
EXPOSE 8080
ENTRYPOINT ["/svc"]
