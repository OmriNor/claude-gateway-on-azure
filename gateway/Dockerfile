# glibc image: the gateway runs only on the native Linux binary (not musl/Alpine).
FROM debian:bookworm-slim

ARG CLAUDE_VERSION
ARG CLAUDE_SHA256
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl \
 && rm -rf /var/lib/apt/lists/* \
 && curl -fsSL "https://downloads.claude.ai/claude-code-releases/${CLAUDE_VERSION}/linux-x64/claude" -o /usr/local/bin/claude \
 && echo "${CLAUDE_SHA256}  /usr/local/bin/claude" | sha256sum -c - \
 && chmod +x /usr/local/bin/claude \
 && claude --version

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh \
 && useradd --system --uid 10001 gateway

USER 10001
ENV CLAUDE_CONFIG_DIR=/tmp/.claude
EXPOSE 8080
ENTRYPOINT ["/entrypoint.sh"]
