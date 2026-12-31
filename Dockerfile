# The redacting view (host/view) runs on the HOST: built and unit-tested here for its OS and
# CPU, so a failing guard test fails `kib build` and nobody installs Go. tools/build-image.sh
# exports it (--target view); the image never holds it. The FUSE mount tests run in CI.
FROM golang:1.27-alpine AS view-build
ARG VIEW_OS=linux VIEW_ARCH=amd64
WORKDIR /k/host/view
COPY host/view/go.mod host/view/go.sum ./
RUN go mod download
COPY host/view/ ./
COPY guest/policy/global.kibignore guest/policy/claude-home.scope /k/guest/policy/
COPY tests/fixtures/redaction /k/tests/fixtures/redaction
RUN go test ./... && export GOOS="$VIEW_OS" GOARCH="$VIEW_ARCH" CGO_ENABLED=0 \
    && go vet ./... && go build -trimpath -o /kib-view .

FROM scratch AS view
COPY --from=view-build /kib-view /

FROM debian:trixie

# Only the basics: languages, services and browsers are the agent's to install per project, into
# its ~/.cache (docs/design-notes/userspace-tools.md).
# --no-install-recommends: recommends were ~a third of this layer.
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    curl ca-certificates git openssh-client wget vim nano \
    # Modern shell tools
    # (shellcheck is NOT here: it is pinned to a release binary further down, with shfmt)
    jq ripgrep fzf fd-find bat tmux \
    # kib's own guest code. python3-cryptography: RS256 for the broker's OAuth service-account
    # grant (kib/broker/oauth.py, lazily imported).
    python3 python3-cryptography \
    # Network and system tools
    # (trixie renamed dnsutils -> bind9-dnsutils)
    netcat-openbsd telnet bind9-dnsutils iputils-ping \
    # What a per-project chrome-headless-shell links (ldd, measured): ~20 MB, so no root later.
    libasound2t64 libatk-bridge2.0-0t64 libatk1.0-0t64 libatomic1 libatspi2.0-0t64 libdbus-1-3 \
    libdrm2 libexpat1 libffi8 libglib2.0-0t64 libnspr4 libnss3 libx11-6 libxau6 libxcb1 \
    libxcomposite1 libxdamage1 libxdmcp6 libxext6 libxfixes3 libxi6 libxkbcommon0 libxrandr2 \
    libxrender1 \
    fontconfig fonts-dejavu fonts-liberation \
    # Audio (PulseAudio client for voice mode)
    pulseaudio-utils libpulse0 \
    # System administration
    gosu procps util-linux \
    # Clipboard support (Wayland)
    wl-clipboard \
    # Misc utilities
    tree less file unzip zip xz-utils \
    # Environment management
    direnv \
    # Required for Claude Code's built-in sandbox
    bubblewrap socat \
    # libgbm without its apt deps: mesa + LLVM (190 MB) are GPU backends headless Chrome never loads.
    && cd /tmp && apt-get download libgbm1 && dpkg-deb -x libgbm1_*.deb gbm \
    && cp -a gbm/usr/lib/*/libgbm.so.1* /usr/local/lib/ && ldconfig && rm -rf libgbm1_*.deb gbm \
    && rm -rf /var/lib/apt/lists/*

# Runtime config for the packages above. Its own RUN so editing it is a seconds-long cached
# rebuild rather than a full re-do of the apt layer.
RUN echo 'eval "$(direnv hook bash)"' >> /etc/bash.bashrc

# Smoke-test the layer above: its own cheap RUN, so editing an assertion re-runs in seconds.
RUN python3 -c "from cryptography.hazmat.primitives.asymmetric import padding; print('cryptography OK')"

# Install packages not available in Debian repos
RUN curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg | dd of=/usr/share/keyrings/githubcli-archive-keyring.gpg \
    && chmod go+r /usr/share/keyrings/githubcli-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" | tee /etc/apt/sources.list.d/github-cli.list > /dev/null \
    && apt-get update \
    && apt-get install -y gh \
    && rm -rf /var/lib/apt/lists/*

# Install uv (Python environment management tool)
RUN curl -LsSf https://astral.sh/uv/install.sh | sh \
    && mv /root/.local/bin/uv /usr/local/bin/uv \
    && mv /root/.local/bin/uvx /usr/local/bin/uvx

# nvm, pinned. /opt/nvm is root-owned and read-only; $NVM_DIR (the session's ~/.cache/nvm) holds
# only the versions, so an NVM_VERSION bump reaches every project.
ARG NVM_VERSION=v0.40.6
RUN git clone --depth 1 --branch "$NVM_VERSION" https://github.com/nvm-sh/nvm.git /opt/nvm \
    && rm -rf /opt/nvm/.git \
    && bash -c '. /opt/nvm/nvm.sh && nvm --version' \
    && chmod -R a+rX /opt/nvm \
    && printf '%s\n' '. /etc/kib-nvm.sh' '. /opt/nvm/bash_completion' >> /etc/bash.bashrc

# Three readers, one file: /etc/bash.bashrc (terminals), $BASH_ENV (a non-interactive `bash -c`)
# and the ~/.bashrc the entrypoint drops. Only that last one reaches Claude's OWN tool calls,
# which replay a snapshot captured from ~/.bashrc and ignore BASH_ENV entirely (measured).
ENV BASH_ENV=/etc/kib-nvm.sh

# pixi: conda-forge packages (services, compilers, system tools) without root. Pinned to the
# sha256 its release publishes, checked here rather than fetched beside the download.
ARG PIXI_VERSION=v0.84.2
RUN set -eu \
    && case "$(uname -m)" in \
        x86_64) sum=6d2a576bde0a7b26533a068fec0aea6e4ee21c36668efc1dc73fce90110906ae ;; \
        aarch64) sum=0957b6352d077bb3ffcce913f90b1e6cfbc6b98888a45d59ee2910e8c4811110 ;; \
        *) echo "unsupported arch: $(uname -m)" >&2; exit 1 ;; \
    esac \
    && curl -fsSL -o /tmp/pixi.tar.gz \
        "https://github.com/prefix-dev/pixi/releases/download/${PIXI_VERSION}/pixi-$(uname -m)-unknown-linux-musl.tar.gz" \
    && echo "$sum  /tmp/pixi.tar.gz" | sha256sum -c - \
    && tar -xzf /tmp/pixi.tar.gz -C /usr/local/bin pixi \
    && rm /tmp/pixi.tar.gz \
    && pixi --version

# Shell lint/format tools, PINNED and fail-hard.
#
# Both are enforced by ./dev.sh lint and by CI, so a floating version means the same code
# passes here and fails there. They used to float: shfmt was fetched as GitHub "latest"
# (formatting drifts between releases) and shellcheck came from apt (drifts with Debian, and
# never matches the CI runner's apt). Release binaries pinned here are the only way the
# container, CI and a host `brew install` can agree — bump these two lines deliberately, and
# keep them in step with .github/workflows/lint.yml and requirements-dev.txt's comment.
#
# Fail-hard on purpose: a silently-missing formatter turns `dev.sh lint` into a no-op.
ARG SHFMT_VERSION=v3.13.1
ARG SHELLCHECK_VERSION=v0.10.0
RUN set -eu \
    && case "$(uname -m)" in \
        x86_64) SHFMT_ARCH=amd64; SC_ARCH=x86_64 ;; \
        aarch64) SHFMT_ARCH=arm64; SC_ARCH=aarch64 ;; \
        armv7l) SHFMT_ARCH=arm; SC_ARCH=armv6hf ;; \
        *) echo "unsupported arch: $(uname -m)" >&2; exit 1 ;; \
    esac \
    && curl -fsSL -o /usr/local/bin/shfmt \
        "https://github.com/mvdan/sh/releases/download/${SHFMT_VERSION}/shfmt_${SHFMT_VERSION}_linux_${SHFMT_ARCH}" \
    && chmod +x /usr/local/bin/shfmt \
    && curl -fsSL "https://github.com/koalaman/shellcheck/releases/download/${SHELLCHECK_VERSION}/shellcheck-${SHELLCHECK_VERSION}.linux.${SC_ARCH}.tar.xz" \
        | tar -xJ -C /tmp \
    && install -m 0755 "/tmp/shellcheck-${SHELLCHECK_VERSION}/shellcheck" /usr/local/bin/shellcheck \
    && rm -rf "/tmp/shellcheck-${SHELLCHECK_VERSION}" \
    && shfmt --version && shellcheck --version

# Create symlinks for fd (some systems call it fdfind)
RUN ln -sf /usr/bin/fdfind /usr/local/bin/fd

# Map the monospace names CSS font stacks lead with onto a font that exists here, so a renderer
# that picks a single family off the stack still lands on a mono face.
RUN printf '%s\n' \
    '<?xml version="1.0"?>' \
    '<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">' \
    '<fontconfig>' \
    '  <alias binding="strong"><family>ui-monospace</family><accept><family>monospace</family></accept></alias>' \
    '  <alias binding="strong"><family>SFMono-Regular</family><accept><family>monospace</family></accept></alias>' \
    '  <alias binding="strong"><family>SF Mono</family><accept><family>monospace</family></accept></alias>' \
    '  <alias binding="strong"><family>Menlo</family><accept><family>monospace</family></accept></alias>' \
    '  <alias binding="strong"><family>Monaco</family><accept><family>monospace</family></accept></alias>' \
    '  <alias binding="strong"><family>Consolas</family><accept><family>monospace</family></accept></alias>' \
    '  <alias binding="strong"><family>Cascadia Mono</family><accept><family>monospace</family></accept></alias>' \
    '  <alias binding="strong"><family>JetBrains Mono</family><accept><family>monospace</family></accept></alias>' \
    '  <alias binding="strong"><family>monospace</family><prefer><family>DejaVu Sans Mono</family><family>Liberation Mono</family></prefer></alias>' \
    '</fontconfig>' > /etc/fonts/conf.d/99-kib-monospace.conf \
    && fc-cache -f \
    && fc-match monospace \
    && fc-match ui-monospace

# Mountpoint parent for the sandbox rules: kib binds guest/policy/etc-CLAUDE.md over
# /etc/claude-code/CLAUDE.md at run time. Above the version bump so it stays cached.
RUN mkdir -p /etc/claude-code

# Install Claude Code via official native installer
# NOTE: everything below this line rebuilds on every Claude Code version bump.
# Keep new apt/tooling layers ABOVE it so a routine upgrade stays a fast, cached build.
ARG CLAUDE_VERSION=latest
RUN echo "Installing Claude Code version: ${CLAUDE_VERSION}" && \
    curl -fsSL https://claude.ai/install.sh | bash && \
    install -m 0755 "$(readlink -f /root/.local/bin/claude)" /usr/local/bin/claude && \
    rm -rf /root/.local/share/claude /root/.local/bin/claude && \
    /usr/local/bin/claude --version && \
    /usr/local/bin/claude --version 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g' | grep -oP '[0-9]+\.[0-9]+\.[0-9]+' | head -1 > /etc/claude-code-version

# Entrypoints + guest shims (after the Claude install so edits don't bust its cache).
#
# The entrypoint is BAKED, not bind-mounted: it is the container's ENTRYPOINT and runs as root,
# so a sandboxed session must not be able to edit it. Changing it needs a rebuild.
COPY guest/entrypoint/docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
COPY guest/entrypoint/kib-nvm.sh /etc/kib-nvm.sh
# The kib package is COPIED here as a fallback, then bind-mounted over at run time from the
# checkout — in the SIDECARS, which are the only containers that import it (the agent's runs no
# kib code). So editing a Python sidecar takes effect on the next container with no rebuild. The broker shim in /usr/local/bin is baked
# because it never changes: one `exec` line that puts /usr/local/lib on sys.path for that
# process only. PYTHONPATH is NOT an image ENV — it would leak into every process the
# agent later runs.
COPY kib /usr/local/lib/kib
COPY guest/bin/broker /usr/local/bin/
# 755, not +x: COPY keeps the checkout's modes, and a 700 script is unreadable to the box's uid.
RUN chmod 755 /usr/local/bin/docker-entrypoint.sh /usr/local/bin/broker \
	&& chmod 644 /etc/kib-nvm.sh \
	&& chmod -R a+rX /usr/local/lib/kib \
	&& python3 -c "import sys; sys.path.insert(0, '/usr/local/lib'); import kib.broker.cli; print('kib package OK')"

ENV SHELL=/bin/bash
ENV TERM=xterm-256color
ENV DISABLE_AUTOUPDATER=1

# What tools/build-image.sh prunes by: each rebuild leaves the old :latest dangling.
LABEL keep-it-in-your-box=1

# Set entrypoint for user management
ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]

# Default command: Run Claude Code
CMD ["claude", "--dangerously-skip-permissions"]
