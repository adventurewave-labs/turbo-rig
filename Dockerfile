# turbo-rig — execution-plane image (server lane)
# Build:  docker buildx build --load -t turbo-rig .
# Run:    docker run -it --rm -v "$HOME:/host-home" turbo-rig
# The rig is a thin layer over bash/git/python/node — the image just pre-installs
# the plane so a server is rig-ready in one pull. Secrets stay OUT of images:
# mount or set them at runtime (scripts/secret.sh), never bake them.
FROM debian:bookworm-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
      bash git curl tar ca-certificates python3 \
    && rm -rf /var/lib/apt/lists/*

# node via nodesource (bookworm's node is ancient) + gh CLI
# setup script is DOWNLOADED with a checked curl, then run — a piped curl
# failure would make bash succeed and apt would silently fall back to
# bookworm's ancient node
RUN curl -fsSL -o /tmp/nodesource_setup.sh https://deb.nodesource.com/setup_22.x \
    && bash /tmp/nodesource_setup.sh \
    && apt-get install -y --no-install-recommends nodejs \
    && rm -rf /var/lib/apt/lists/* /tmp/nodesource_setup.sh
# gh CLI — pinned, checksummed, arch-aware (the cli.github.com apt suite is
# gone; supply-chain rule: exact version + sha256, bumped by deliberate PR)
ARG GH_VERSION=2.103.3
ARG TARGETARCH
RUN case "$TARGETARCH" in amd64|arm64) ;; *) echo "unsupported arch: $TARGETARCH" >&2; exit 1;; esac \
    && curl -fsSL -o /tmp/gh.tgz "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_${TARGETARCH}.tar.gz" \
    && expected=$(case "$TARGETARCH" in \
         amd64) echo "4c806978ffce1cec70853302a56d70ac6da4f19bae7adca4e1a8ab00633dd91d" ;; \
         arm64) echo "ee32df2323c8847f5fac6cb6b4b69ca75828e9329a8f22f677021f7b3306ce63" ;; \
       esac) \
    && echo "$expected  /tmp/gh.tgz" | sha256sum -c - \
    && tar -xzf /tmp/gh.tgz -C /tmp \
    && mv "/tmp/gh_${GH_VERSION}_linux_${TARGETARCH}/bin/gh" /usr/local/bin/gh \
    && rm -rf /tmp/gh* \
    && gh --version

COPY . /opt/turbo-rig
RUN bash /opt/turbo-rig/scripts/bootstrap.sh   # fails the build on failure — no swallowing

WORKDIR /workspace
ENTRYPOINT ["/bin/bash"]
