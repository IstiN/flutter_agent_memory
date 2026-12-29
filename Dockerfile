# Memory HTTP service (issue #9) — AOT-compiled Dart server in a slim image.
#
#   docker build -t flutter_agent_memory_server .
#   docker run -p 8787:8787 -e FA_MEMORY_TOKEN=secret -v fa_memory:/data \
#     flutter_agent_memory_server
#
# The memory files live in the mounted volume (/data/memory). Cloud Run
# passes the port via $PORT (default 8787); the bearer token comes from
# FA_MEMORY_TOKEN (the server refuses to start without it unless
# --allow-anonymous is passed explicitly).

FROM dart:stable AS build
WORKDIR /app
COPY pubspec.yaml pubspec.lock ./
RUN dart pub get
COPY bin bin
COPY lib lib
RUN dart compile exe bin/memory_server.dart -o /app/memory_server

FROM debian:bookworm-slim
RUN apt-get update \
  && apt-get install -y --no-install-recommends ca-certificates \
  && rm -rf /var/lib/apt/lists/*
COPY --from=build /app/memory_server /usr/local/bin/memory_server
ENV MEMORY_DIR=/data/memory
EXPOSE 8787
VOLUME ["/data"]
ENTRYPOINT ["memory_server", "--dir", "/data/memory", "--token-env", "FA_MEMORY_TOKEN"]
