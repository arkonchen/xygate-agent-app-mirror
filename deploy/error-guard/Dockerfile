FROM golang:1.24-alpine AS builder

WORKDIR /src
COPY go.mod main.go main_test.go ./
RUN go test -v ./... && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/xygate-error-guard .

FROM alpine:3.21
RUN addgroup -S app && adduser -S -G app app
USER app
COPY --from=builder /out/xygate-error-guard /usr/local/bin/xygate-error-guard
EXPOSE 3001
ENTRYPOINT ["/usr/local/bin/xygate-error-guard"]
