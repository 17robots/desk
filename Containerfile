# Minimal production OCI container image for `desk` control plane & edge ingress.
# Security guidance:
# - Runs as unprivileged non-root user `desk` (UID/GID 10001) with mode 0700 state dir `/var/lib/desk`.
# - When exposing `--bind 0.0.0.0` or `--bind ::`, always pass `--tls-cert` and `--tls-key`
#   (or terminate TLS in front of the container) and supply `DESK_TOKEN` and `DESK_MASTER_KEY`
#   (or `DESK_KMS_KEY`) via runtime secret environment variables (never baked into the image).
# - Pin base image to a release digest (debian:bookworm-slim@sha256:...) in CI release builds.
FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates libsqlite3-0 libssl3 \
    && rm -rf /var/lib/apt/lists/* \
    && useradd -r -u 10001 -m -d /var/lib/desk desk \
    && chmod 0700 /var/lib/desk
COPY build/desk /usr/local/bin/desk
RUN chmod 0755 /usr/local/bin/desk
USER 10001:10001
WORKDIR /var/lib/desk
EXPOSE 7443 8080
ENTRYPOINT ["/usr/local/bin/desk"]
CMD ["server", "--bind", "0.0.0.0", "--port", "7443", "--ui"]
