# AIDE dev container: OpenCode + Claude Code + Flutter/Dart + Playwright + git.
# Every version is an ARG so Renovate can bump it and CI can rebuild.
# Docker CLI and compose binaries come from the official images (pinned).
# renovate: datasource=docker depName=docker
ARG DOCKER_CLI_VERSION=29.10.2
# renovate: datasource=docker depName=docker/compose-bin
ARG COMPOSE_VERSION=v5.8.1
FROM docker:${DOCKER_CLI_VERSION}-cli AS docker-cli
FROM docker/compose-bin:${COMPOSE_VERSION} AS compose-bin
FROM debian:13-slim

# renovate: datasource=npm depName=@opencode/cli
ARG OPENCODE_VERSION=2.5.1
# Flutter is NOT in the image: the entrypoint clones it into the sdks mount.
# FLUTTER_VERS (env, optional): empty = stable channel, or a tag such as 3.50.2.
# renovate: datasource=npm depName=@playwright/mcp
ARG PLAYWRIGHT_MCP_VERSION=0.0.87
# Must equal the playwright-core version of the MCP above, else two Chromium builds are needed.
ARG PLAYWRIGHT_VERSION=1.66.0-alpha-2026-12-10
# Claude Code comes from the signed apt repo. Empty = newest "stable" build.
ARG CLAUDE_CODE_VERSION=

ENV DEBIAN_FRONTEND=noninteractive \
    PLAYWRIGHT_BROWSERS_PATH=/opt/playwright \
    USE_BUILTIN_RIPGREP=0

# Base tools. Flutter needs: curl git unzip xz-utils zip libglu1-mesa.
RUN apt-get update && apt-get install -y --no-install-recommends \
      bash bubblewrap ca-certificates curl gnupg git openssh-client \
      nodejs npm python3 python3-pip python3-yaml \
      gosu pandoc ripgrep shellcheck socat unzip xz-utils zip libglu1-mesa \
 && pandoc --version \
 && rm -rf /var/lib/apt/lists/* /usr/share/doc /usr/share/man /usr/share/info /usr/share/lintian \
 && find /usr/share/locale -mindepth 1 -maxdepth 1 ! -name 'en*' ! -name 'C' -exec rm -rf {} +

# Claude Code: official apt repo.
RUN install -d -m 0755 /etc/apt/keyrings \
 && curl -fsSL https://downloads.claude.ai/keys/claude-code.asc -o /etc/apt/keyrings/claude-code.asc \
 && echo "deb [signed-by=/etc/apt/keyrings/claude-code.asc] https://downloads.claude.ai/claude-code/apt/stable stable main" \
      > /etc/apt/sources.list.d/claude-code.list \
 && apt-get update \
 && if [ -n "$CLAUDE_CODE_VERSION" ]; then apt-get install -y claude-code="${CLAUDE_CODE_VERSION}"; \
    else apt-get install -y claude-code; fi \
 && rm -rf /var/lib/apt/lists/* /usr/share/doc /usr/share/man /usr/share/info /usr/share/lintian \
 && find /usr/share/locale -mindepth 1 -maxdepth 1 ! -name 'en*' ! -name 'C' -exec rm -rf {} +

# Docker CLI and compose plugin: static binaries only, NO daemon, NO socket.
# For "docker compose config" and install.sh --dry-run checks. Do not set DOCKER_HOST.
COPY --from=docker-cli /usr/local/bin/docker /usr/local/bin/docker
COPY --from=compose-bin /docker-compose /usr/local/lib/docker/cli-plugins/docker-compose

# OpenCode, pinned: ONE self-contained binary from the baseline package (runs on every x64 CPU,
# including VMs that hide AVX2). No npm, no node_modules, no JS wrapper. The build fails if the
# download or the unpack fails; the last command proves the binary runs.
RUN set -e; \
    tmp="$(mktemp -d)"; \
    curl -fsSL "https://registry.npmjs.org/@opencode/cli-linux-x64-baseline/-/cli-linux-x64-baseline-${OPENCODE_VERSION}.tgz" -o "$tmp/opencode.tgz"; \
    tar -xzf "$tmp/opencode.tgz" -C "$tmp"; \
    install -m 755 "$tmp/package/bin/opencode" /usr/local/bin/opencode; \
    rm -rf "$tmp"; \
    opencode --version


# openusage: usage readings for the usage skill. Pinned release binary, checksum checked, MIT
# (author Jan Baraniewski, see THIRD-PARTY-LICENSES.md). Cookie reading and the hub are NOT used:
# the usage skill must never run "openusage hub" or enable browser cookies. Its update check
# contacts GitHub: the usage skill tells the user to check for updates by hand.
# renovate: datasource=github-releases depName=janekbaraniewski/openusage
ARG OPENUSAGE_VERSION=0.26.3
ARG OPENUSAGE_SHA256=171aae210ff93f423b0a7b6be276a1ccda2045c53ebe9db6362364b841225960
RUN set -e; \
    tmp="$(mktemp -d)"; \
    curl -fsSL "https://github.com/janekbaraniewski/openusage/releases/download/v${OPENUSAGE_VERSION}/openusage_${OPENUSAGE_VERSION}_linux_amd64.tar.gz" -o "$tmp/openusage.tgz"; \
    echo "${OPENUSAGE_SHA256}  $tmp/openusage.tgz" | sha256sum -c -; \
    tar -xzf "$tmp/openusage.tgz" -C "$tmp"; \
    bin="$(find "$tmp" -type f -name openusage | head -1)"; \
    install -m 755 "$bin" /usr/local/bin/openusage; \
    rm -rf "$tmp"; \
    openusage --version

# Playwright + ONE Chromium. The MCP brings its own playwright-core, which wants its own Chromium build.
# PLAYWRIGHT_VERSION is pinned to that same version (npm view @playwright/mcp@VERSION dependencies), so the
# global CLI and the MCP want the same build, and only the MCP's copy installs the browser.
RUN npm install -g "playwright@${PLAYWRIGHT_VERSION}" "@playwright/mcp@${PLAYWRIGHT_MCP_VERSION}" \
 && MCP_CORE="$(node -p "require('path').dirname(require.resolve('playwright-core/package.json',{paths:[require('child_process').execSync('npm root -g').toString().trim()+'/@playwright/mcp']}))")" \
 && node "$MCP_CORE/cli.js" install --only-shell --with-deps chromium \
 && echo "Chromium installed for playwright-core $(node -p "require('$MCP_CORE/package.json').version") (global playwright ${PLAYWRIGHT_VERSION}):" && ls /opt/playwright \
 && chmod -R a+rX /opt/playwright

# User aide: uid 1000, gid 100 (group "users" exists in Debian).
# The image starts as root; the entrypoint drops to aide with gosu.
RUN useradd -m -u 1000 -g 100 -s /bin/bash aide \
 && mkdir -p /home/aide/staff /home/aide/sdks /home/aide/projects \
 && chown aide:users /home/aide/sdks /home/aide/projects
# The entrypoint sets FLUTTER_HOME and PATH from AIDE_HOME.
RUN git config --system --add safe.directory '*'
# For "docker exec": the entrypoint's PATH does not reach it. Default AIDE_HOME only.
ENV PATH="/home/aide/sdks/flutter/bin:/home/aide/sdks/flutter/bin/cache/dart-sdk/bin:${PATH}"

COPY aide-entrypoint.sh /usr/local/bin/aide-entrypoint.sh
COPY aide-staff-update.sh /usr/local/bin/aide-staff-update
COPY aide-sandbox-run.sh /usr/local/bin/aide-sandbox-run
COPY scripts/db-paths.py /usr/local/bin/aide-db-paths
COPY scripts/merge-apply.py /usr/local/bin/aide-merge-apply
# The staff store API, run by the store service in compose. Code comes from the image, never from a mount.
COPY store/store-server.py store/staffdb.py /usr/local/lib/aide-store/
# The environment file for the agents, and the OpenCode system config that loads it.
COPY etc/ /etc/
# Old alias name: installs made before the rename still call aide-office-update.
RUN ln -s aide-staff-update /usr/local/bin/aide-office-update
RUN chmod 755 /usr/local/bin/aide-entrypoint.sh /usr/local/bin/aide-staff-update /usr/local/bin/aide-sandbox-run /usr/local/bin/aide-db-paths /usr/local/bin/aide-merge-apply \
 && chmod -R a+rX /etc/aide /etc/opencode

WORKDIR /home/aide/staff
EXPOSE 4096
ENTRYPOINT ["/usr/local/bin/aide-entrypoint.sh"]
CMD ["opencode", "serve", "--hostname", "0.0.0.0", "--port", "4096"]
