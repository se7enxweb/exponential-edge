# SPDX-License-Identifier: GPL-2.0-or-later
# Exponential Edge: build with the official Swift image, run on a small Ubuntu base.

FROM swift:6.0-noble AS build
WORKDIR /build
COPY Package.* ./
RUN swift package resolve
COPY Sources ./Sources
COPY Tests ./Tests
RUN swift build -c release --product exp-edge --static-swift-stdlib \
 && mkdir /staging \
 && cp "$(swift build -c release --show-bin-path)/exp-edge" /staging/exp-edge

FROM ubuntu:noble
# libcurl4 and libxml2: FoundationNetworking (the Exponential Swift client uses URLSession).
RUN export DEBIAN_FRONTEND=noninteractive \
 && apt-get -q update \
 && apt-get -q install -y --no-install-recommends ca-certificates tzdata libcurl4 libxml2 curl \
 && rm -rf /var/lib/apt/lists/*
RUN useradd --uid 10001 --user-group --create-home --system --skel /dev/null --home-dir /app edge \
 && mkdir -p /config /data \
 && chown edge:edge /config /data
WORKDIR /app
COPY --from=build --chown=edge:edge /staging/exp-edge /app/exp-edge
COPY --chown=edge:edge deploy/docker/edge.example.json /config/edge.json
USER edge:edge
ENV EXP_EDGE_CONFIG=/config/edge.json
EXPOSE 8080
VOLUME ["/data"]
HEALTHCHECK --interval=15s --timeout=3s --start-period=5s CMD curl -fs http://127.0.0.1:8080/_edge/health/live || exit 1
ENTRYPOINT ["/app/exp-edge"]
CMD ["serve", "--hostname", "0.0.0.0", "--port", "8080"]
