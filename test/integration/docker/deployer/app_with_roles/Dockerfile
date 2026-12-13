FROM nginx:1-alpine-slim

COPY default.conf /etc/nginx/conf.d/default.conf
COPY cluster-server cluster-worker thrust supervised-entry /usr/local/bin/

ARG COMMIT_SHA
RUN echo $COMMIT_SHA > /usr/share/nginx/html/version && \
    mkdir -p /usr/share/nginx/html/versions && \
    echo "version" > /usr/share/nginx/html/versions/$COMMIT_SHA && \
    echo "hidden" > /usr/share/nginx/html/versions/.hidden && \
    echo "Up!" > /usr/share/nginx/html/up
