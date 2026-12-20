# Minimal production OCI container image for `desk` control plane & edge ingress.
# Security: when exposing `--bind 0.0.0.0`, always pass `--tls-cert` and `--tls-key`
# (or terminate TLS in front of the container) and provide `DESK_TOKEN` via secret env.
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
