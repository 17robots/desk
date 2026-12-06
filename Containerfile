# Minimal production OCI container image for `desk` control plane & edge ingress.
FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl libsqlite3-0 libssl3 \
    && rm -rf /var/lib/apt/lists/* \
    && useradd -r -u 10001 -m -d /var/lib/desk desk
COPY build/desk /usr/local/bin/desk
RUN chmod 0755 /usr/local/bin/desk
USER 10001:10001
WORKDIR /var/lib/desk
EXPOSE 7443 8080 443
ENTRYPOINT ["/usr/local/bin/desk"]
CMD ["server", "--bind", "0.0.0.0", "--port", "7443", "--ui"]
