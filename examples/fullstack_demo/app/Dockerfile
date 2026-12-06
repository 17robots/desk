FROM docker.io/library/alpine:3.20
ARG APP_NAME=fullstack-demo
ENV APP_NAME=${APP_NAME}
WORKDIR /srv
COPY serve.sh respond.sh /srv/
RUN chmod +x /srv/serve.sh /srv/respond.sh
EXPOSE 18080
CMD ["/srv/serve.sh"]
