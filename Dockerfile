# syntax=docker/dockerfile:1.7
# Stages are ordered so slow, stable components are never invalidated by frequent npm updates.
# A version of `latest` tracks upstream on every build: the stage ADDs the upstream's release metadata first, BuildKit re-fetches it each build, and the layers after it rebuild only when a new release changes it.

ARG CODEX_VERSION=latest
# MEASURED on arm64, 2026-09-30: this tag is Node v24.21.0 with npm 11.19.0 on the same Debian 12 and glibc 2.36 as 22-bookworm (v22.23.3, npm 10.9.9), and a level-4 build with every latest-tracking tool unpinned passes coder-verify (AGENTS.md "Node 24" has the per-tool results and the npm install-script warning).
ARG NODE_TAG=24-bookworm
# The native core is built in this image, on the same Debian 12 as NODE_TAG, so its glibc symbol versions cannot exceed what the final image provides.
ARG RUST_TAG=1.99-bookworm
ARG VISION_GLIBC_MAX=2.36
ARG DOTNET_CHANNEL=10.0
ARG PAC_VERSION=latest
ARG PLAYWRIGHT_VERSION=1.56.0
ARG PLAYWRIGHT_MCP_VERSION=0.0.41
ARG PWSH_VERSION=latest
ARG OMP_VERSION=31.3.0
ARG NERDFONT_VERSION=3.5.1
ARG NERDFONT_PACK=CascadiaCode
ARG PA_CLI_VERSION=latest
ARG POWER_APPS_VERSION=1.4.0
ARG READABILITY_VERSION=0.6.0
ARG JSDOM_VERSION=30.1.0
ARG TURNDOWN_VERSION=7.2.4
# coder-workspace-mcp's document readers: .docx, .xlsx, .pptx, and GFM tables for turndown.
ARG MAMMOTH_VERSION=1.13.0
ARG EXCELJS_VERSION=4.4.0
ARG JSZIP_VERSION=3.10.2
ARG TURNDOWN_GFM_VERSION=1.0.68
# A YAML-to-JSON CLI for the render checks and for reading a rendered patch by hand.
ARG YAML_VERSION=2.9.1
ARG NVIM_VERSION=0.12.5
ARG YAML_LS_VERSION=1.24.0
ARG VSCODE_LS_VERSION=4.10.0
ARG TS_LS_VERSION=6.0.0
ARG TYPESCRIPT_VERSION=5.9.3
ARG COPILOT_VERSION=latest
ARG CLD_VERSION=latest
ARG LAZYGIT_VERSION=0.65.1
# A 0.x release likely to move; its release tag has no leading "v".
ARG TERMIDE_VERSION=0.35.0
ARG WITH_BROWSER=1
# 1 installs the cdh web bundle in ./coder-harness (dep/scripts/fetch-harness.sh); 0 needs no such folder in the build context.
ARG CODER_HARNESS=0
# Cumulative: 1 Codex, 2 +Copilot, 3 +Antigravity, 4 +cld.
ARG CODER_AGENT_HARNESS=1

FROM node:${NODE_TAG} AS aptbase
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
# Required for apt cache mounts: otherwise apt deletes the .deb files the cache exists to keep.
RUN rm -f /etc/apt/apt.conf.d/docker-clean \
 && echo 'Binary::apt::APT::Keep-Downloaded-Packages "true";' > /etc/apt/apt.conf.d/keep-cache \
 && mkdir -p /opt/playwright

FROM aptbase AS dotnet
ARG DOTNET_CHANNEL
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update && apt-get install -y --no-install-recommends ca-certificates wget
RUN wget -qO /tmp/dotnet-install.sh https://dot.net/v1/dotnet-install.sh \
 && chmod +x /tmp/dotnet-install.sh \
 && /tmp/dotnet-install.sh --channel "${DOTNET_CHANNEL}" --install-dir /usr/share/dotnet \
 && rm /tmp/dotnet-install.sh

# --tool-path is user-agnostic; a global dotnet tool install is per-user and would not survive a USER switch.
FROM dotnet AS pactool
ARG PAC_VERSION
ENV DOTNET_ROOT=/usr/share/dotnet \
    PATH=/usr/share/dotnet:$PATH \
    DOTNET_CLI_TELEMETRY_OPTOUT=1 \
    DOTNET_NOLOGO=1
ADD https://api.nuget.org/v3-flatcontainer/microsoft.powerapps.cli.tool/index.json /tmp/pac-versions.json
RUN --mount=type=cache,target=/root/.nuget/packages,sharing=locked \
    if [ "$PAC_VERSION" = latest ]; then pin=; else pin="--version $PAC_VERSION"; fi \
 && dotnet tool install --tool-path /opt/pac $pin Microsoft.PowerApps.CLI.Tool \
 && /opt/pac/pac help >/dev/null

FROM node:${NODE_TAG} AS nodetools
ARG PLAYWRIGHT_VERSION
ARG PLAYWRIGHT_MCP_VERSION
ARG CODEX_VERSION
ARG PA_CLI_VERSION
ARG POWER_APPS_VERSION
ARG READABILITY_VERSION
ARG JSDOM_VERSION
ARG TURNDOWN_VERSION
ARG MAMMOTH_VERSION
ARG EXCELJS_VERSION
ARG JSZIP_VERSION
ARG TURNDOWN_GFM_VERSION
ARG YAML_VERSION
ARG YAML_LS_VERSION
ARG VSCODE_LS_VERSION
ARG TS_LS_VERSION
ARG TYPESCRIPT_VERSION
ARG COPILOT_VERSION
ARG CLD_VERSION
ARG CLD_PACKAGE=@anthropic-ai/claude-code
ENV npm_config_prefix=/opt/nodetools
RUN --mount=type=cache,target=/root/.npm,sharing=locked \
    npm install -g \
      @microsoft/power-apps@${POWER_APPS_VERSION} \
      playwright@${PLAYWRIGHT_VERSION} \
      @playwright/mcp@${PLAYWRIGHT_MCP_VERSION} \
      @mozilla/readability@${READABILITY_VERSION} \
      jsdom@${JSDOM_VERSION} \
      turndown@${TURNDOWN_VERSION} \
      yaml@${YAML_VERSION}
RUN --mount=type=cache,target=/root/.npm,sharing=locked \
    npm install -g \
      yaml-language-server@${YAML_LS_VERSION} \
      vscode-langservers-extracted@${VSCODE_LS_VERSION} \
      typescript-language-server@${TS_LS_VERSION} \
      typescript@${TYPESCRIPT_VERSION}
RUN --mount=type=cache,target=/root/.npm,sharing=locked \
    npm install -g \
      mammoth@${MAMMOTH_VERSION} \
      exceljs@${EXCELJS_VERSION} \
      jszip@${JSZIP_VERSION} \
      @joplin/turndown-plugin-gfm@${TURNDOWN_GFM_VERSION}
ADD https://registry.npmjs.org/@microsoft/power-apps-cli/${PA_CLI_VERSION} /tmp/pa-cli.json
RUN --mount=type=cache,target=/root/.npm,sharing=locked \
    npm install -g @microsoft/power-apps-cli@${PA_CLI_VERSION}
ADD https://registry.npmjs.org/@openai/codex/${CODEX_VERSION} /tmp/codex.json
RUN --mount=type=cache,target=/root/.npm,sharing=locked \
    npm install -g @openai/codex@${CODEX_VERSION}
# Declared after Codex so changing the level does not invalidate the layers above.
ARG CODER_AGENT_HARNESS
ADD https://registry.npmjs.org/@github/copilot/${COPILOT_VERSION} /tmp/copilot.json
RUN --mount=type=cache,target=/root/.npm,sharing=locked \
    case "$CODER_AGENT_HARNESS" in 1|2|3|4) ;; \
      *) echo "CODER_AGENT_HARNESS: (got '$CODER_AGENT_HARNESS')" >&2; exit 1 ;; \
    esac \
 && if [ "$CODER_AGENT_HARNESS" -ge 2 ]; then npm install -g @github/copilot@${COPILOT_VERSION}; fi
# Vision spawns the agent as `cld`. The launcher pins the config dir too, because without the variable the CLI keeps .claude.json in $HOME, outside the mounted ~/.claude.
ADD https://registry.npmjs.org/${CLD_PACKAGE}/${CLD_VERSION} /tmp/cld.json
RUN --mount=type=cache,target=/root/.npm,sharing=locked \
    if [ "$CODER_AGENT_HARNESS" -ge 4 ]; then \
      npm install -g ${CLD_PACKAGE}@${CLD_VERSION} \
      && printf '#!/bin/sh\nexport CLAUDE_CONFIG_DIR="$HOME/.claude"\nexec /opt/nodetools/bin/claude "$@"\n' > /opt/nodetools/bin/cld \
      && chmod 0755 /opt/nodetools/bin/cld; \
    fi
# Shell globs naming the variables the agent CLIs take a credential from, read off copilot's `help environment` and the strings of the agy and cld binaries. The Vision server's allow-listed child environment reads this file to keep them from dev servers and to hand them to the agent subprocess; Codex takes OPENAI_API_KEY and CODEX_API_KEY, and coder-llm-env exports CODER_LLM_KEY_* for Codex from the key files under /run/coder/llm.
RUN install -d /usr/local/share/coder \
 && printf '%s\n' \
      'COPILOT_GITHUB_TOKEN' \
      'COPILOT_PROVIDER_API_KEY*' \
      'COPILOT_PROVIDER_BEARER_TOKEN' \
      'COPILOT_PROVIDER_HEADERS' \
      'GH_TOKEN' \
      'GITHUB_TOKEN' \
      'OPENAI_API_KEY' \
      'CODEX_API_KEY' \
      'CODER_LLM_KEY_*' \
      'GEMINI_API_KEY' \
      'GOOGLE_API_KEY' \
      'ANTHROPIC_*_KEY' \
      'ANTHROPIC_*TOKEN*' \
      'CLAUDE_CODE_OAUTH_*' \
      'CLAUDE_CODE_API_KEY*' \
      'CLAUDE_CODE_CLIENT_KEY*' \
    > /usr/local/share/coder/agent-credential-env
# Prebuilt native files can arrive owned by a CI runner's uid; only wrongly owned entries are chowned to keep the layer small.
RUN find /opt/nodetools ! -user root -exec chown -h root:root {} +

# PowerShell Core, for the wrapper module and the PowerShell-first Power Platform admin surface.
FROM aptbase AS pwsh
ARG PWSH_VERSION
ARG TARGETARCH
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update && apt-get install -y --no-install-recommends ca-certificates wget
# The release's hash list is both the cache key and the source of the latest version; it is UTF-16 with CRLF line endings, so tr flattens it before matching.
ADD https://github.com/PowerShell/PowerShell/releases/latest/download/hashes.sha256 /tmp/pwsh-latest.sha256
RUN case "${TARGETARCH:-amd64}" in \
      amd64) PWSH_ARCH=x64   ;; \
      arm64) PWSH_ARCH=arm64 ;; \
      *) echo "pwsh: unsupported TARGETARCH '${TARGETARCH}'" >&2; exit 1 ;; \
    esac \
 && if [ "$PWSH_VERSION" = latest ]; then \
      PWSH_VERSION="$(tr -d '\0\r' < /tmp/pwsh-latest.sha256 | sed -nE "s/^.*powershell-([0-9.]+)-linux-${PWSH_ARCH}\.tar\.gz$/\1/p")"; \
    fi \
 && { [ -n "$PWSH_VERSION" ] || { echo "pwsh: could not resolve the latest version" >&2; exit 1; }; } \
 && mkdir -p /opt/microsoft/powershell/7 \
 && wget -qO /tmp/pwsh.tar.gz \
      "https://github.com/PowerShell/PowerShell/releases/download/v${PWSH_VERSION}/powershell-${PWSH_VERSION}-linux-${PWSH_ARCH}.tar.gz" \
 && tar --no-same-owner -xzf /tmp/pwsh.tar.gz -C /opt/microsoft/powershell/7 \
 && rm -f /tmp/pwsh.tar.gz \
 && chmod +x /opt/microsoft/powershell/7/pwsh

# Pinned release instead of the upstream script's latest, so the prompt is reproducible.
FROM aptbase AS ohmyposh
ARG OMP_VERSION
ARG TARGETARCH
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update && apt-get install -y --no-install-recommends ca-certificates wget unzip
RUN case "${TARGETARCH:-amd64}" in \
      amd64) OMP_ARCH=amd64 ;; \
      arm64) OMP_ARCH=arm64 ;; \
      *) echo "oh-my-posh: unsupported TARGETARCH '${TARGETARCH}'" >&2; exit 1 ;; \
    esac \
 && REL="https://github.com/JanDeDobbeleer/oh-my-posh/releases/download/v${OMP_VERSION}" \
 && mkdir -p /opt/oh-my-posh/bin /opt/oh-my-posh/themes \
 && wget -qO /opt/oh-my-posh/bin/oh-my-posh "${REL}/posh-linux-${OMP_ARCH}" \
 && chmod 0755 /opt/oh-my-posh/bin/oh-my-posh \
 && wget -qO /tmp/themes.zip "${REL}/themes.zip" \
 && unzip -q -o /tmp/themes.zip -d /opt/oh-my-posh/themes \
 && rm -f /tmp/themes.zip \
 && chmod 0644 /opt/oh-my-posh/themes/*.omp.* \
 && /opt/oh-my-posh/bin/oh-my-posh --version

# The image had no editor, so git commit, rebase -i and add -p failed with "cannot run editor".
FROM aptbase AS neovim
ARG TARGETARCH
ARG NVIM_VERSION
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates wget git curl
# --no-same-owner: the tarballs record uid 1001, which would make coder own the extracted files.
RUN case "${TARGETARCH:-amd64}" in \
      amd64) NVIM_ARCH=x86_64 ;; \
      arm64) NVIM_ARCH=arm64  ;; \
      *) echo "nvim: unsupported TARGETARCH '${TARGETARCH}'" >&2; exit 1 ;; \
    esac \
 && mkdir -p /opt/nvim \
 && wget -qO /tmp/nvim.tar.gz \
      "https://github.com/neovim/neovim/releases/download/v${NVIM_VERSION}/nvim-linux-${NVIM_ARCH}.tar.gz" \
 && tar --no-same-owner -xzf /tmp/nvim.tar.gz -C /opt/nvim --strip-components=1 \
 && rm -f /tmp/nvim.tar.gz \
 && /opt/nvim/bin/nvim --version

COPY dep/docker/nvim/sysinit.vim   /etc/xdg/nvim/sysinit.vim
COPY dep/docker/nvim/lazy-lock.json /opt/nvim/lazy-lock.json

# lazy.nvim is cloned here and pinned by Lazy! restore; HOME is redirected so this root RUN leaves nothing root-owned under a user's home.
RUN mkdir -p /tmp/nvim-build /opt/nvim/state \
 && export HOME=/tmp/nvim-build \
 && git clone --filter=blob:none --branch=stable \
      https://github.com/folke/lazy.nvim.git /opt/nvim/lazy/lazy.nvim \
 && /opt/nvim/bin/nvim --headless -i NONE '+Lazy! install' +qa \
 && /opt/nvim/bin/nvim --headless -i NONE '+Lazy! restore' +qa \
 && /opt/nvim/bin/nvim --headless -i NONE \
      -c 'TSInstallSync! yaml json lua bash typescript markdown markdown_inline powershell' \
      -c 'qa!' \
 && test -f /opt/nvim/lazy/nvim-treesitter/parser/yaml.so \
 && test -f /opt/nvim/lazy/nvim-lspconfig/lua/lspconfig.lua \
 && rm -rf /tmp/nvim-build /opt/nvim/state \
 && mkdir -p /opt/nvim/state

FROM aptbase AS lazygit
ARG LAZYGIT_VERSION
ARG TARGETARCH
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update && apt-get install -y --no-install-recommends ca-certificates wget
RUN case "${TARGETARCH:-amd64}" in \
      amd64) LG_ARCH=x86_64 ;; \
      arm64) LG_ARCH=arm64  ;; \
      *) echo "lazygit: unsupported TARGETARCH '${TARGETARCH}'" >&2; exit 1 ;; \
    esac \
 && mkdir -p /opt/lazygit/bin \
 && wget -qO /tmp/lazygit.tar.gz \
      "https://github.com/jesseduffield/lazygit/releases/download/v${LAZYGIT_VERSION}/lazygit_${LAZYGIT_VERSION}_linux_${LG_ARCH}.tar.gz" \
 && tar --no-same-owner -xzf /tmp/lazygit.tar.gz -C /opt/lazygit/bin lazygit \
 && rm -f /tmp/lazygit.tar.gz \
 && chmod 0755 /opt/lazygit/bin/lazygit \
 && /opt/lazygit/bin/lazygit --version

# Static musl tarball: no glibc floor to track, and dpkg work in a builder stage does not survive COPY --from. No checksum is published.
FROM aptbase AS termide
ARG TERMIDE_VERSION
ARG TARGETARCH
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update && apt-get install -y --no-install-recommends ca-certificates wget
# TARGETARCH must be re-declared here or it silently defaults to amd64.
RUN case "${TARGETARCH:-amd64}" in \
      amd64) TERMIDE_ARCH=x86_64  ;; \
      arm64) TERMIDE_ARCH=aarch64 ;; \
      *) echo "termide: unsupported TARGETARCH '${TARGETARCH}'" >&2; exit 1 ;; \
    esac \
 && mkdir -p /opt/termide \
 && wget -qO /tmp/termide.tar.gz \
      "https://github.com/termide/termide/releases/download/${TERMIDE_VERSION}/termide-${TERMIDE_VERSION}-${TERMIDE_ARCH}-unknown-linux-musl.tar.gz" \
 && tar --no-same-owner -xzf /tmp/termide.tar.gz -C /opt/termide \
 && rm -f /tmp/termide.tar.gz \
 && chmod 0755 /opt/termide/termide \
 && /opt/termide/termide --version

# Installed under root-owned /opt on purpose: the self-updater skips itself when the install directory is not writable, so never make /opt/antigravity writable by coder.
FROM aptbase AS antigravity
ARG TARGETARCH
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update && apt-get install -y --no-install-recommends ca-certificates wget jq
# The channel serves only its newest build; its manifest names that build's tarball URL and SHA-512.
ADD https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/linux_${TARGETARCH:-amd64}.json /tmp/agy.json
ARG CODER_AGENT_HARNESS
# The directory always exists so the final stage's COPY works at every level.
RUN mkdir -p /opt/antigravity \
 && if [ "$CODER_AGENT_HARNESS" -ge 3 ]; then \
      AGY_URL="$(jq -er .url /tmp/agy.json)" \
      && AGY_SHA="$(jq -er .sha512 /tmp/agy.json)" \
      && wget -qO /tmp/agy.tar.gz "${AGY_URL}" \
      && echo "${AGY_SHA}  /tmp/agy.tar.gz" | sha512sum -c - \
      && tar --no-same-owner -xzf /tmp/agy.tar.gz -C /opt/antigravity antigravity \
      && rm -f /tmp/agy.tar.gz \
      && mv /opt/antigravity/antigravity /opt/antigravity/agy \
      && chmod 0755 /opt/antigravity/agy \
      && /opt/antigravity/agy --version; \
    fi

FROM aptbase AS nerdfont
ARG NERDFONT_VERSION
ARG NERDFONT_PACK
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update && apt-get install -y --no-install-recommends ca-certificates wget unzip
RUN DIR="/usr/local/share/fonts/NerdFonts/${NERDFONT_PACK}" \
 && mkdir -p "$DIR" \
 && wget -qO /tmp/font.zip \
      "https://github.com/ryanoasis/nerd-fonts/releases/download/v${NERDFONT_VERSION}/${NERDFONT_PACK}.zip" \
 && unzip -q -o -j /tmp/font.zip -d "$DIR" \
 && rm -f /tmp/font.zip \
 && find "$DIR" -type f ! -name '*.ttf' ! -name '*.otf' -delete \
 && chmod 0644 "$DIR"/* \
 && test "$(find "$DIR" -name '*.ttf' -o -name '*.otf' | wc -l)" -gt 0

# Plain install, not --with-deps: apt packages installed in a builder stage do not travel through COPY --from.
FROM node:${NODE_TAG} AS chromium
ARG PLAYWRIGHT_VERSION
ENV PLAYWRIGHT_BROWSERS_PATH=/opt/playwright
RUN --mount=type=cache,target=/root/.npm,sharing=locked \
    npm install -g playwright@${PLAYWRIGHT_VERSION} \
 && playwright install chromium
FROM chromium AS browsersel-1
FROM aptbase  AS browsersel-0
FROM browsersel-${WITH_BROWSER} AS browsersel

# The shipped cdh web bundle (npm tarballs, see coder-harness/VERSION; dep/scripts/fetch-harness.sh fills the folder) installed into /opt/harness.
# The bundle carries its own make-package.mjs, so the installer always matches its tarballs. Same base image and libc as the final stage, so the glibc native addon matches.
# Some tarballs (e.g. @larksuite/cli) unpack owned by their packer's uid, which can be coder's; only wrongly owned entries are chowned, as for /opt/nodetools.
FROM node:${NODE_TAG} AS harness-1
COPY coder-harness /tmp/coder-harness
WORKDIR /opt/harness
RUN --mount=type=cache,target=/root/.npm,sharing=locked \
    test -f /tmp/coder-harness/make-package.mjs \
      || { echo 'coder-harness/ holds no cdh web bundle; run dep/scripts/fetch-harness.sh' >&2; exit 1; } \
 && node /tmp/coder-harness/make-package.mjs /tmp/coder-harness package.json \
 && npm install --no-audit --no-fund --package-lock=false \
 && install -d bin \
 && ln -s ../node_modules/.bin/cdh bin/cdh \
 && ./bin/cdh --version \
 && find /opt/harness ! -user root -exec chown -h root:root {} +
FROM aptbase AS harness-0
RUN install -d /opt/harness
FROM harness-${CODER_HARNESS} AS harness

# The only stage with a Rust toolchain; the final image receives the built addon and nothing else of it.
FROM rust:${RUST_TAG} AS visioncore
ARG TARGETARCH
ARG VISION_GLIBC_MAX
WORKDIR /vision
COPY vision/Cargo.toml vision/Cargo.lock ./
COPY vision/crates ./crates
COPY vision/packages/core/index.d.ts ./packages/core/index.d.ts
RUN --mount=type=cache,target=/usr/local/cargo/registry,sharing=locked \
    --mount=type=cache,target=/vision/target,sharing=locked \
    case "$TARGETARCH" in amd64) node_arch=x64 ;; arm64) node_arch=arm64 ;; \
      *) echo "visioncore: the native core is built for amd64 and arm64 only (got '$TARGETARCH')" >&2; exit 1 ;; \
    esac \
 && cargo test -p vision-napi --locked \
 && cargo build --release -p vision-napi --locked \
 && install -D target/release/libvision_napi.so "/out/vision-core.linux-${node_arch}-gnu.node" \
 && newest=$(objdump -T "/out/vision-core.linux-${node_arch}-gnu.node" | grep -o 'GLIBC_[0-9.]*' | sed 's/GLIBC_//' | sort -uV | tail -n 1) \
 && echo "visioncore: the addon needs glibc ${newest:-none} at most (limit ${VISION_GLIBC_MAX})" \
 && [ "$(printf '%s\n%s\n' "${newest:-0}" "$VISION_GLIBC_MAX" | sort -V | tail -n 1)" = "$VISION_GLIBC_MAX" ]

# Keeps only what `pnpm install` reads, so the install layer's key is the manifests and not the sources, and a new workspace needs no COPY line.
FROM node:${NODE_TAG} AS visionmanifests
WORKDIR /vision
COPY vision/ ./
RUN find . -type f ! -name package.json ! -name pnpm-lock.yaml ! -name pnpm-workspace.yaml ! -name .npmrc -delete

# pnpm exists in this stage only; what ships is deploy output, the built SPA and a launcher, run by the image's own Node.
FROM node:${NODE_TAG} AS visionbuild
WORKDIR /vision
COPY --from=visionmanifests /vision ./
RUN corepack enable && pnpm --version \
 || { echo "visionbuild: corepack could not provide the pnpm pinned in vision/package.json" >&2; exit 1; }
RUN --mount=type=cache,target=/root/.local/share/pnpm/store,sharing=locked \
    pnpm install --frozen-lockfile
COPY vision/ ./
COPY --from=visioncore /out/ ./packages/core/
RUN pnpm -r build
# install sets the exec bit itself because a Windows checkout does not carry one. pnpm's deploy output also carries its 0600 workspace state, tsbuildinfo files and a dependency spec naming this stage's /vision; none of that ships, and the spec becomes the version node_modules holds.
RUN --mount=type=cache,target=/root/.local/share/pnpm/store,sharing=locked \
    pnpm --filter @vision/server deploy --prod /deploy \
 && install -d /opt/vision/apps/server /opt/vision/apps/web \
 && mv /deploy/node_modules /opt/vision/node_modules \
 && mv /deploy/package.json /deploy/dist /opt/vision/apps/server/ \
 && mv apps/web/dist /opt/vision/apps/web/dist \
 && install -D -m 0755 bin/vision /opt/vision/bin/vision \
 && rm -f /opt/vision/node_modules/.pnpm-workspace-state-v1.json \
 && find /opt/vision -name '*.tsbuildinfo' -delete \
 && node -e 'const fs=require("fs"),f="/opt/vision/apps/server/package.json",p=JSON.parse(fs.readFileSync(f,"utf8")); \
      for(const n of Object.keys(p.dependencies||{})) if(p.dependencies[n].includes("file:///vision/")) p.dependencies[n]=JSON.parse(fs.readFileSync("/opt/vision/node_modules/"+n+"/package.json","utf8")).version; \
      fs.writeFileSync(f,JSON.stringify(p,null,2)+"\n")' \
 && chmod -R go+rX /opt/vision

FROM aptbase AS final
ARG WITH_BROWSER

RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl wget git jq less unzip procps ripgrep dos2unix \
      openssh-server openssh-client \
      w3m lynx links2 \
      dbus-x11 gnome-keyring libsecret-1-0 libsecret-tools \
      libicu72 fontconfig \
      python3-minimal \
      poppler-utils

# Least-volatile first.
COPY --from=dotnet      /usr/share/dotnet /usr/share/dotnet
COPY --from=browsersel  /opt/playwright   /opt/playwright
COPY --from=harness     /opt/harness      /opt/harness
COPY --from=ohmyposh    /opt/oh-my-posh   /opt/oh-my-posh
COPY --from=nerdfont    /usr/local/share/fonts/NerdFonts /usr/local/share/fonts/NerdFonts
COPY --from=neovim      /opt/nvim         /opt/nvim
COPY --from=lazygit     /opt/lazygit      /opt/lazygit
COPY --from=termide     /opt/termide      /opt/termide
# Last: the stages that track latest, each rebuilt whenever upstream releases.
COPY --from=pwsh        /opt/microsoft/powershell/7 /opt/microsoft/powershell/7
COPY --from=pactool     /opt/pac          /opt/pac
COPY --from=nodetools   /opt/nodetools    /opt/nodetools
COPY --from=nodetools   /usr/local/share/coder/agent-credential-env /usr/local/share/coder/agent-credential-env
COPY --from=antigravity /opt/antigravity /opt/antigravity
COPY dep/docker/lazygit/config.yml /opt/lazygit/config.yml
# Staged in /opt because ~/.gemini is a host bind mount that masks anything baked into it; the entrypoint installs it if absent.
COPY dep/docker/antigravity/settings.json /opt/antigravity/settings.json
RUN ln -s /opt/microsoft/powershell/7/pwsh /usr/local/bin/pwsh \
 && ln -s /opt/oh-my-posh/bin/oh-my-posh   /usr/local/bin/oh-my-posh \
 && ln -s /opt/nvim/bin/nvim               /usr/local/bin/nvim \
 && ln -s /opt/nvim/bin/nvim               /usr/local/bin/vi \
 && ln -s /opt/nvim/bin/nvim               /usr/local/bin/vim \
 && ln -s /opt/lazygit/bin/lazygit         /usr/local/bin/lazygit \
 && ln -s /opt/termide/termide             /usr/local/bin/termide \
 && ln -s /opt/termide/termide             /usr/local/bin/edit \
 && { [ ! -x /opt/antigravity/agy ] || ln -s /opt/antigravity/agy /usr/local/bin/agy; }

# A symlink rather than an alias so it works in ssh, docker exec, pwsh and scripts, not just interactive bash.

# Written after the pwsh COPY, which would overwrite it; $PSHOME is the only profile location that is image state.
COPY dep/docker/powershell/profile.ps1 /opt/microsoft/powershell/7/profile.ps1

# Some Power Platform modules are Windows-only or only partly work on Linux; see the README's known limitations.
# limitations before relying on a cmdlet here.
RUN pwsh -NoLogo -NoProfile -c "\
      \$ErrorActionPreference='Stop'; \
      Set-PSRepository PSGallery -InstallationPolicy Trusted; \
      Install-Module PSScriptAnalyzer, Pester -Scope AllUsers -Force -AcceptLicense; \
      Install-Module Microsoft.PowerApps.Administration.PowerShell, Microsoft.PowerApps.PowerShell \
                    -Scope AllUsers -Force -AcceptLicense -AllowClobber" \
 && pwsh -NoLogo -NoProfile -c "Get-Module -ListAvailable PSScriptAnalyzer,Pester | Select-Object -First 1" >/dev/null

RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    if [ "$WITH_BROWSER" = "1" ]; then /opt/nodetools/bin/playwright install-deps chromium; fi
# Build args so a Linux host can match its own ids; a native Docker bind mount keeps the host's numeric owner.
ARG CODER_UID=1001
ARG CODER_GID=1001
RUN for kind in passwd group; do \
      if [ "$kind" = passwd ]; then id="$CODER_UID"; else id="$CODER_GID"; fi; \
      owner="$(getent "$kind" "$id" | cut -d: -f1 || true)"; \
      case "$owner" in \
        '') ;; \
        node) if [ "$kind" = passwd ]; then userdel node && rm -rf /home/node; else groupdel node; fi ;; \
        *) echo "CODER_$([ "$kind" = passwd ] && echo UID || echo GID)=$id is taken by '$owner' in the base image" >&2; exit 1 ;; \
      esac; \
    done \
 && groupadd -g "$CODER_GID" coder \
 && useradd -m -s /bin/bash -u "$CODER_UID" -g coder coder \
 && mkdir -p /work /run/coder /etc/ssh/keys /run/sshd \
             /home/coder/.codex /home/coder/.agents \
             /home/coder/.copilot /home/coder/.gemini /home/coder/.claude /home/coder/.ssh \
             /home/coder/.local/share/keyrings \
             /home/coder/.local/share/Microsoft \
             /home/coder/.npm /home/coder/.nuget \
 && chown -R coder:coder /home/coder /work /run/coder \
 && chmod 700 /home/coder/.ssh

COPY dep/docker/bin/           /usr/local/bin/
COPY dep/docker/profile.d/     /etc/profile.d/
COPY dep/docker/environment    /etc/environment
# pam_env cannot expand variables, so the default uid literal is rewritten to the built one.
RUN sed -i "s|^XDG_RUNTIME_DIR=.*|XDG_RUNTIME_DIR=\"/run/user/${CODER_UID}\"|" /etc/environment
# What dep/linux/bin/coder compares against `id -u` before creating a container.
LABEL coder.uid="${CODER_UID}" coder.gid="${CODER_GID}"
COPY dep/docker/sshd_config    /etc/ssh/sshd_config.coder
COPY dep/docker/entrypoint.sh  /usr/local/bin/coder-entrypoint
COPY dep/docker/healthcheck.sh /usr/local/bin/coder-healthcheck
COPY dep/docker/llm/           /etc/coder/llm/
# ~/.config is a named volume that masks anything baked into it, so the config is staged here and installed by the entrypoint if absent.
COPY dep/docker/termide/config.toml /usr/local/share/coder/termide/config.toml
COPY dep/docker/fonts/local.conf /etc/fonts/local.conf
COPY dep/docker/nvim/sysinit.vim /etc/xdg/nvim/sysinit.vim
RUN fc-cache -f >/dev/null && fc-match monospace

# Safety net behind .gitattributes: a stray CR lands inside YAML and JSON string values without causing a parse error.
RUN dos2unix -q /usr/local/bin/coder-* /usr/local/bin/codex /usr/local/bin/xdg-open /usr/local/bin/page2text \
               /etc/profile.d/10-coder.sh /etc/ssh/sshd_config.coder /etc/environment \
               /opt/microsoft/powershell/7/profile.ps1 \
               /etc/xdg/nvim/sysinit.vim \
               /opt/lazygit/config.yml \
               /opt/antigravity/settings.json \
               /etc/coder/llm/codex/instructions.md \
 && chmod +x /usr/local/bin/coder-browser /usr/local/bin/coder-doctor \
             /usr/local/bin/coder-persist-env \
             /usr/local/bin/coder-render-codex \
             /usr/local/bin/coder-genai-compat /usr/local/bin/codex \
             /usr/local/bin/coder-git-credential \
             /usr/local/bin/coder-banner /usr/local/bin/coder-menu \
             /usr/local/bin/coder-entrypoint \
             /usr/local/bin/coder-healthcheck \
             /usr/local/bin/coder-posh-theme /usr/local/bin/coder-font \
             /usr/local/bin/coder-verify /usr/local/bin/coder-playwright-mcp \
             /usr/local/bin/coder-workspace-mcp \
             /usr/local/bin/coder-vision /usr/local/bin/coder-harness-web \
             /usr/local/bin/xdg-open /usr/local/bin/page2text \
 && chmod 644 /usr/local/bin/coder-keyring-init /usr/local/bin/coder-llm-env \
 && ln -s /usr/local/bin/coder-menu /usr/local/bin/menu

# A symlink, not a shell wrapper: help is a bash builtin and a PowerShell function, so a file on PATH can never claim that name.

RUN sed -i "1a [ -r /etc/profile.d/10-coder.sh ] && . /etc/profile.d/10-coder.sh" \
        /home/coder/.bashrc

# Last of the COPYs, so a change to Vision re-runs only the layers below; the tree stays root-owned, and the data folder is coder's because a container run without the mount still has to write there.
COPY --from=visionbuild /opt/vision /opt/vision
RUN ln -s /opt/vision/bin/vision /usr/local/bin/vision \
 && install -d -o coder -g coder /data/vision

ENV HOME=/home/coder \
    DOTNET_ROOT=/usr/share/dotnet \
    DOTNET_CLI_TELEMETRY_OPTOUT=1 \
    DOTNET_NOLOGO=1 \
    CODEX_HOME=/home/coder/.codex \
    COPILOT_HOME=/home/coder/.copilot \
    CLAUDE_CONFIG_DIR=/home/coder/.claude \
    COPILOT_AUTO_UPDATE=false \
    PLAYWRIGHT_BROWSERS_PATH=/opt/playwright \
    BROWSER=/usr/local/bin/coder-browser \
    NPM_CONFIG_CACHE=/home/coder/.npm \
    NUGET_PACKAGES=/home/coder/.nuget/packages \
    TERM=xterm-256color \
    COLORTERM=truecolor \
    LANG=C.UTF-8 \
    EDITOR=/usr/local/bin/nvim \
    VISUAL=/usr/local/bin/nvim \
    XDG_RUNTIME_DIR=/run/user/${CODER_UID} \
    LG_CONFIG_FILE=/opt/lazygit/config.yml,/home/coder/.config/lazygit/config.yml \
    POSH_THEMES_PATH=/opt/oh-my-posh/themes \
    CODER_POSH_THEME=powerline \
    VISION_HOME=/opt/vision \
    VISION_HOST=0.0.0.0 \
    VISION_PORT=9999 \
    VISION_DATA_DIR=/data/vision \
    PATH=/usr/local/bin:/opt/nodetools/bin:/opt/pac:/usr/share/dotnet:/home/coder/.dotnet/tools:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin

# The static Vision variables come from the ENV above, so an ssh session running the vision CLI reads the values docker exec does.
RUN for v in VISION_HOME VISION_HOST VISION_PORT VISION_DATA_DIR; do \
      sed -i "s|^${v}=.*|${v}=\"${!v}\"|" /etc/environment \
   && sed -i "s|^export ${v}=.*|export ${v}=${!v}|" /etc/profile.d/10-coder.sh; \
    done

# Last, so a level change only re-runs the layers below; the wrappers compare the label against .env before creating a container.
ARG CODER_AGENT_HARNESS
# The argument is invisible at runtime, so the level is written into the two files that pam_env and login shells read, and then into the ENV that docker exec reads.
RUN sed -i "s|^CODER_AGENT_HARNESS=.*|CODER_AGENT_HARNESS=\"${CODER_AGENT_HARNESS}\"|" /etc/environment \
 && sed -i "s|^export CODER_AGENT_HARNESS=.*|export CODER_AGENT_HARNESS=${CODER_AGENT_HARNESS}|" /etc/profile.d/10-coder.sh
ENV CODER_AGENT_HARNESS=${CODER_AGENT_HARNESS}
LABEL coder.harness="${CODER_AGENT_HARNESS}"
# Symlinked into /usr/local/bin because that leads every PATH, ssh login shells included. Persisted state lives in the shared coder-config volume at ~/.config.
# cdh reads its state directory from DSH_HOME.
RUN if [ -x /opt/harness/bin/cdh ]; then \
      ln -s /opt/harness/bin/cdh /usr/local/bin/cdh \
   && printf '%s\n' 'DSH_HOME="/home/coder/.config/cdh"' >> /etc/environment \
   && printf '%s\n' 'export DSH_HOME=/home/coder/.config/cdh' >> /etc/profile.d/10-coder.sh; \
    fi
ENV DSH_HOME=/home/coder/.config/cdh
RUN coder-verify
EXPOSE 22 3000 5173 9999
# start-interval probes every 3s while the container is still starting, so the
# wrappers see `healthy` seconds after sshd binds instead of at the next 30s
# tick - the gap that used to expire their wait. start-period is the ceiling on
# a first boot (host keys, volume reclaim) during which a failing probe does not
# count against retries. Both need Docker 25 or newer.
HEALTHCHECK --interval=30s --timeout=5s --start-period=180s --start-interval=3s --retries=3 \
  CMD /usr/local/bin/coder-healthcheck
WORKDIR /work
ENTRYPOINT ["/usr/local/bin/coder-entrypoint"]
CMD ["sshd"]
