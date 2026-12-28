# One image, two entry points:
#   console.mjs  web panel (public, no Docker access)
#   agent.mjs    fixed actions on insforge-mp (internal only, has the Docker socket)
# No npm dependencies: Node's standard library only.
FROM alpine:3.22
RUN apk add --no-cache nodejs bash openssl findutils coreutils sed grep tar \
      docker-cli docker-cli-compose
WORKDIR /app
COPY . /app
# A fresh named volume inherits this ownership, so the console can keep its SSO key.
RUN mkdir -p /data && chown nobody:nobody /data
USER nobody
EXPOSE 8080 9100
