# syntax=docker/dockerfile:1
#
# ttyd comes from vendor/ttyd, not from apt. That submodule is initialed85/ttyd, a fork of tsl0922/ttyd
# pinned to 1.7.7 — the same release apt installs — and the point of owning it is the browser client:
# ttyd embeds its whole UI as a generated header (src/html.h) whose xterm.js half is built from
# vendor/xterm.js, also a fork, by hack/build-ttyd-client.sh. The image build therefore needs no node
# toolchain at all: it compiles the header that is already committed in the fork. See README.md.
FROM ubuntu:26.04 AS ttyd-builder

RUN apt update && \
    apt install -y --no-install-recommends build-essential cmake libwebsockets-dev libjson-c-dev libuv1-dev zlib1g-dev

COPY vendor/ttyd /src/ttyd
WORKDIR /src/ttyd

RUN cmake -B build -DCMAKE_BUILD_TYPE=Release && \
    cmake --build build --parallel "$(nproc)" && \
    install -m 0755 build/ttyd /usr/local/bin/ttyd && \
    /usr/local/bin/ttyd --version | grep -q slopyphus

FROM ubuntu:26.04

SHELL ["/bin/bash", "-lic"]

# ttyd is deliberately absent here: the binary is COPY'd from the builder stage above. What is installed
# are the libraries that binary needs, and `ldd` is not enough to answer that: libwebsockets loads its
# libuv event loop plugin by dlopen (`lws_create_context: failed to load evlib_uv` is how it complains,
# at start, in a way that looks like a ttyd bug and not a missing package), so the .so is a runtime
# dependency that no linker output mentions. libuv1t64 and friends are the t64-renamed runtime packages
# Ubuntu 26.04 uses; the names come from `dpkg -S` on the .so paths, not from guessing.
RUN apt update && \
    apt install -y tmux curl unzip ca-certificates ripgrep fd-find libatomic1 locales software-properties-common \
        zlib1g libjson-c5 libuv1t64 libssl3t64 libcap2 libzstd1 libwebsockets19t64 libwebsockets-evlib-uv tzdata && \
        locale-gen en_US.UTF-8 && \
        update-locale LANG=en_US.UTF-8

ENV LANG=en_US.UTF-8
ENV LC_ALL=en_US.UTF-8
ENV TZ=Australia/Perth

RUN add-apt-repository ppa:trzsz/ppa
RUN apt update && apt install -y trzsz libsixel-bin

RUN install -m 0755 -d /etc/apt/keyrings
RUN curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
RUN chmod a+r /etc/apt/keyrings/docker.asc

RUN echo "Types: deb" >> /etc/apt/sources.list.d/docker.sources
RUN echo "URIs: https://download.docker.com/linux/ubuntu" >> /etc/apt/sources.list.d/docker.sources
RUN echo "Suites: $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")" >> /etc/apt/sources.list.d/docker.sources
RUN echo "Components: stable" >> /etc/apt/sources.list.d/docker.sources
RUN echo "Architectures: $(dpkg --print-architecture)" >> /etc/apt/sources.list.d/docker.sources
RUN echo "Signed-By: /etc/apt/keyrings/docker.asc" >> /etc/apt/sources.list.d/docker.sources

RUN apt update && apt install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

RUN curl -LsSf https://astral.sh/uv/install.sh | sh
RUN echo 'export PATH=$PATH:/root/.local/bin' >> /root/.bashrc
RUN . /root/.bashrc && uv python install --default python3.12

RUN curl -fsSL https://bun.sh/install | bash

RUN curl -L https://go.dev/dl/go1.27.3.linux-amd64.tar.gz -O

RUN tar -C /usr/local -xzf go1.27.3.linux-amd64.tar.gz
RUN echo 'export PATH=$PATH:/usr/local/go/bin' >> /root/.bashrc

RUN curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.8/install.sh | PROFILE="${BASH_ENV}" bash
RUN . /root/.nvm/nvm.sh && nvm install --lts
RUN . /root/.nvm/nvm.sh && npm install -g typescript

RUN . /root/.nvm/nvm.sh && yes | curl -fsSL https://pi.dev/install.sh | sh

RUN echo 'export PATH=$PATH:/root/.pi/agent/bin' >> /root/.bashrc
RUN echo 'export PATH=$PATH:/usr/bin/versions/node/v24.22.1/bin' >> /root/.bashrc

RUN bash -c 'curl -LO "https://dl.k8s.io/release/$(curl -L -s https://dl.k8s.io/release/stable.txt)/bin/linux/amd64/kubectl" && mv kubectl /usr/local/bin/ && chmod +x /usr/local/bin/kubectl'

COPY .tmux.conf /root/.tmux.conf
# tmux-smooth-scroll (github.com/azorng/tmux-smooth-scroll), vendored with one patch to src/init.sh - see
# the comment there. It is in the repo rather than cloned at build time because the build must be
# reproducible without a network fetch of a third party's main branch, and there is no TPM in this image.
COPY tmux-smooth-scroll /usr/local/share/tmux-smooth-scroll
COPY docker-entrypoint.sh /docker-entrypoint.sh

# The fork's binary, at the same path apt would have used, so anything that resolves `ttyd` by name
# (docker-entrypoint.sh, an agent's own shell) finds it without knowing the difference.
COPY --from=ttyd-builder /usr/local/bin/ttyd /usr/bin/ttyd
RUN ttyd --version && ttyd --version | grep -q slopyphus

# No Pi extensions are baked into this image. They come from the pi-ed package, installed per pod by the
# entrypoint hook (`pi install git:github.com/initialed85/pi-ed`, see home-ops
# clusters/dev/applications/slopyphus/configmap-credentials.yaml), which writes /root/.pi/agent/settings.json
# and whose package.json declares `extensions: ["./extensions"]`. Four copies used to be COPYed here as
# .ts files, and that was a second source rather than a safety net: Pi loaded both and disambiguated the
# duplicates in /v1/commands (`queue-reload:1`), and the copies here were frozen at 2026-10-29 while the
# package had moved on (compaction-summary-guard 2026-11-03, queue-reload 2026-11-20), so the stale one
# loaded alongside the current one.
#
# That hook declares an unpinned git source, which resolves to the repo's default branch, so the tag that is
# supposed to be a roll boundary constrained nothing. The pin is applied in docker-entrypoint.sh (see the
# PI_ED_REF block there) after the hook runs, because re-installing the same source unpinned replaces a
# pinned declaration. This Dockerfile pins nothing: there is no package source in it to pin.
#
# The trade being signed: if a pod's hook fails, that pod now has no extensions at all rather than four
# leftovers. That fails loudly, not silently - docker-entrypoint.sh exits 1 on a failed hook (see its
# line 23), so the pod crash-loops and Argo keeps the last healthy revision.

# Inline images for a pane. tmux discards a bare OSC 1337 and Pi's fullscreen TUI switches its own image output
# off before it starts, so neither half of the problem is fixed by the other: tools/pi-images.sh runs Pi in the
# mode where images are emitted at all, and tools/tmux-osc-wrap.py wraps whatever the program writes into the DCS
# tmux is willing to carry. Neither is wired into the pane command; `pi-images` is a command a person runs.
RUN mkdir -p /usr/local/share/slopyphus
COPY tools/tmux-osc-wrap.py /usr/local/share/slopyphus/tmux-osc-wrap.py
COPY tools/pi-images.sh /usr/local/bin/pi-images
COPY tools/patch-pi-tui.js /usr/local/share/slopyphus/patch-pi-tui.js
RUN chmod 0755 /usr/local/share/slopyphus/tmux-osc-wrap.py /usr/local/bin/pi-images /usr/local/share/slopyphus/patch-pi-tui.js

# git, and the ssh client it drives, are hard runtime requirements of a pod, not build-time niceties:
# docker-entrypoint-hook.sh does `git clone ssh://git@github.com/...` and `git pull` on the agent's own repo,
# and `pi install git:github.com/...` shells out to git ("Error: spawn git ENOENT"). Without them every agent
# pod fails the hook, and docker-entrypoint.sh exits 1 on a failed hook, so the whole namespace crash-loops
# and the only symptom in the log is line 12: git: command not found.
#
# They used to be here by accident rather than by request: `apt install -y docker-ce ...` pulled a Recommends
# closure (git, git-man, liberror-perl, perl, openssh-client, less, patch, xauth and the X11 libs ssh drags
# in), and Docker 29.10.0 dropped that closure -- compare /var/log/apt/history.log in the two images built
# from the same Dockerfile: 29.9.3 installed 290 packages with git marked `automatic`, 29.10.0 installed 269
# and git is simply absent. Nothing in this Dockerfile mentioned git either time. That is the whole reason
# this is stated explicitly and asserted below: a dependency that arrives through a third party's Recommends
# can vanish in a mirror refresh, and it fails at boot in every pod rather than at build.
#
# A separate layer, deliberately placed after the download layers rather than as one more word in the apt
# line above: editing that line invalidates everything below it (uv, go, nvm, the pi installer, kubectl),
# which turns a two-minute rebuild into a ten-minute one for a package that nothing else depends on.
# --no-install-recommends so this layer is exactly these three and the closure is ours to change.
RUN apt update && \
    apt install -y --no-install-recommends git openssh-client less && \
    rm -rf /var/lib/apt/lists/*

# The assertion is the point of the layer, not decoration: if the package ever stops installing, the image
# build fails and Argo keeps the last good tag, instead of fourteen agents crash-looping on a :latest nobody
# read.
RUN git --version && ssh -V

# betterleaks: the secret scanner that home-ops' leakscan wraps (hack/leakscan/ in home-ops).
# Baked into the agent image so every pod can run its own pre-commit and commit-msg hooks, and so the
# nightly secret-scan CronJob finds it on PATH instead of downloading at scan time.
#
# Three gotchas that each cost home-ops a cycle (measured 2026-12-11):
#   - the asset name has NO leading v: betterleaks_2.0.0-rc.19_linux_x64.tar.gz for tag v2.0.0-rc.19
#   - github.com's release redirect answers 404 with a 9-byte body from this network, while
#     api.github.com's browser_download_url succeeds - resolve through the API
#   - extract with --no-same-owner when the build user lacks CAP_CHOWN: the archive stores uid/gid 1001,
#     and tar fails without it
#
# The version is pinned; a checksum mismatch fails the build rather than shipping a different binary.
ARG BETTERLEAKS_VERSION=2.0.0-rc.19
ARG BETTERLEAKS_SHA256_AMD64=01392a0a02579254281c3fb113ea27bc8cf566934eed3122993c88babaf2d8e7
ARG BETTERLEAKS_SHA256_ARM64=82fe427ddb5bf157890559eb6db7ccdd9379d09b3df768148926c48d1d65f2b0
RUN set -eux; \
    # python3 parses the release JSON below. It lives in /root/.local/bin (uv's install dir, line ~59), which
    # .bashrc puts on PATH - but every other layer here sources its env explicitly rather than trusting the
    # login shell to have, so this does too. Without it a build-box PATH quirk fails the build on a missing
    # python3 rather than on anything wrong with the release.
    export PATH="$PATH:/root/.local/bin"; \
    ARCH=$(dpkg --print-architecture); \
    case "$ARCH" in \
        amd64) BL_ARCH=x64;   BL_SHA="$BETTERLEAKS_SHA256_AMD64" ;; \
        arm64) BL_ARCH=arm64; BL_SHA="$BETTERLEAKS_SHA256_ARM64" ;; \
        *) echo "unsupported architecture: $ARCH" >&2; exit 1 ;; \
    esac; \
    NAME="betterleaks_${BETTERLEAKS_VERSION}_linux_${BL_ARCH}.tar.gz"; \
    URL=$(curl -sf "https://api.github.com/repos/betterleaks/betterleaks/releases/tags/v${BETTERLEAKS_VERSION}" \
        | python3 -c "import json,sys; d=json.load(sys.stdin); print([a['browser_download_url'] for a in d.get('assets',[]) if a['name']=='$NAME'][0])"); \
    curl -sfL -o /tmp/betterleaks.tar.gz "$URL"; \
    echo "${BL_SHA}  /tmp/betterleaks.tar.gz" | sha256sum -c -; \
    tar xzf /tmp/betterleaks.tar.gz -C /tmp --no-same-owner; \
    install -m 0755 /tmp/betterleaks /usr/local/bin/betterleaks; \
    rm -f /tmp/betterleaks.tar.gz /tmp/betterleaks; \
    betterleaks version | grep -q "$BETTERLEAKS_VERSION" || { echo "betterleaks version mismatch" >&2; exit 1; }

# GitHub CLI (gh), requested by Ed via home-ops (2026-12). Binary only: no token or credential is baked
# here - gh auth persistence is mounted by home-ops as a shared volume, so this layer only puts the `gh`
# binary on PATH. Resolving the asset through api.github.com rather than github.com's release redirect is
# the same workaround betterleaks documents above (the redirect answers 404 with a 9-byte body from this
# network; the API's browser_download_url succeeds). Unlike betterleaks, gh names its archives with Go arch
# strings that match `dpkg --print-architecture` directly (amd64/arm64), so there is no remapping. The
# version and both checksums are pinned; a mismatch fails the build rather than shipping a different
# binary, and the installed `gh --version` is asserted so a bad layer cannot reach a pod.
ARG GH_VERSION=2.107.0
ARG GH_SHA256_AMD64=3ff57ee1d323cf8ccb836f8fa4e59b9490aec0ebf596478e90f2ddd796bbb270
ARG GH_SHA256_ARM64=2aa49071b5cc4665ae6f3af7d513f874fa9a648daf0aa4107f0630444ffbca1f
RUN set -eux; \
    export PATH="$PATH:/root/.local/bin"; \
    ARCH=$(dpkg --print-architecture); \
    case "$ARCH" in \
        amd64) GH_SHA="$GH_SHA256_AMD64" ;; \
        arm64) GH_SHA="$GH_SHA256_ARM64" ;; \
        *) echo "unsupported architecture: $ARCH" >&2; exit 1 ;; \
    esac; \
    NAME="gh_${GH_VERSION}_linux_${ARCH}.tar.gz"; \
    URL=$(curl -sf "https://api.github.com/repos/cli/cli/releases/tags/v${GH_VERSION}" \
        | python3 -c "import json,sys; d=json.load(sys.stdin); print([a['browser_download_url'] for a in d.get('assets',[]) if a['name']=='$NAME'][0])"); \
    curl -sfL -o /tmp/gh.tar.gz "$URL"; \
    echo "${GH_SHA}  /tmp/gh.tar.gz" | sha256sum -c -; \
    tar xzf /tmp/gh.tar.gz -C /tmp --no-same-owner; \
    install -m 0755 "/tmp/gh_${GH_VERSION}_linux_${ARCH}/bin/gh" /usr/local/bin/gh; \
    rm -rf /tmp/gh.tar.gz "/tmp/gh_${GH_VERSION}_linux_${ARCH}"; \
    gh --version | grep -q "$GH_VERSION" || { echo "gh version mismatch" >&2; exit 1; }

# leakscan hooks and the --no-verify guard (home-ops hack/leakscan; its README states "agents must not use
# --no-verify"). Vendored byte-identical to home-ops hack/leakscan minus baseline.txt, gen_known.py and
# README.md, which only the nightly full-history CronJob uses and which runs from a home-ops checkout, not
# this image. The entrypoint runs `leakscan install` at boot to generate the hooks and point core.hooksPath
# at them; this layer places the files and proves the chain is sound before any pod depends on it.
#
# The git wrapper lives at /usr/local/bin/git, ahead of /usr/bin/git on PATH. core.hooksPath alone does not
# stop `git commit --no-verify` (or its short form `-n`, measured 2026-12-11 to skip hooks identically), so
# the refusal has to sit in front of git itself; there is no git config that makes the flag an error.
COPY tools/leakscan /usr/local/share/slopyphus/leakscan
COPY tools/git-leakscan-guard /usr/local/bin/git
RUN set -eux; \
    chmod 0755 /usr/local/bin/git /usr/local/share/slopyphus/leakscan/leakscan; \
    test -r /usr/local/share/slopyphus/leakscan/rules/house.toml; \
    test -r /usr/local/share/slopyphus/leakscan/allowlist.txt; \
    bash -n /usr/local/share/slopyphus/leakscan/leakscan; \
    bash -n /usr/local/bin/git; \
    # behaviour, tested by full path so it does not depend on PATH order: the guard refuses --no-verify
    # before exec'ing git, printing why (it exits 1 without running git, so this holds outside a repo)
    out=$(/usr/local/bin/git commit --no-verify 2>&1 || true); \
    printf '%s' "$out" | grep -q "refused" || { echo "git guard did not refuse --no-verify: $out" >&2; exit 1; }; \
    # shadowing: a bare `git` in a login shell must resolve to the guard, not /usr/bin/git, or the refusal
    # never runs for an agent's commit. This is the runtime property the whole control rests on.
    [ "$(command -v git)" = "/usr/local/bin/git" ] || { echo "git resolves to $(command -v git), not the guard at /usr/local/bin/git" >&2; exit 1; }; \
    # pass-through: ordinary git still works through the guard, or every pod's clone/pull breaks at boot
    /usr/local/bin/git --version >/dev/null

WORKDIR /workspace

# Deliberately not the place where the package ref is pinned: at this point in the build no package is
# configured yet (the per-pod hook is what writes settings.json), so this reconciles nothing and there is no
# source string here to pin. The pin lives in docker-entrypoint.sh, where the declaration actually exists.
RUN pi update && pi update --extensions

ENTRYPOINT [ "/docker-entrypoint.sh" ]
CMD []
