# The sandbox runner: debian-slim with the docker CLI and compose only. It holds the docker socket,
# so it has nothing else. Built by CI from the repo root: docker build -f sandbox-runner/Dockerfile .
# renovate: datasource=docker depName=docker
ARG DOCKER_CLI_VERSION=29.10.2
# renovate: datasource=docker depName=docker/compose-bin
ARG COMPOSE_VERSION=v5.8.1
FROM docker:${DOCKER_CLI_VERSION}-cli AS docker-cli
FROM docker/compose-bin:${COMPOSE_VERSION} AS compose-bin
FROM debian:13-slim
COPY --from=docker-cli /usr/local/bin/docker /usr/local/bin/docker
COPY --from=compose-bin /docker-compose /usr/local/lib/docker/cli-plugins/docker-compose
COPY aide-sandbox-runner.sh /usr/local/bin/aide-sandbox-runner
RUN chmod 755 /usr/local/bin/aide-sandbox-runner
ENTRYPOINT ["/usr/local/bin/aide-sandbox-runner"]
