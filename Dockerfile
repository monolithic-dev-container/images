# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Stage 1: Extract RedisInsight from official image
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# 公式イメージはマルチアーキテクチャ対応（amd64/arm64）
# Docker が自動的に現在のアーキテクチャに対応したイメージを選択
FROM redis/redisinsight@sha256:5a3015f1e220c8e3ffe9c4cab0677e118880a885ca584244fcc8c90a74b0e13f AS redisinsight-source

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Stage 2: Node.js LTS for RedisInsight native addon rebuild
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
FROM node:22-bookworm AS redisinsight-builder

# RedisInsightアプリケーションをコピー
COPY --from=redisinsight-source /usr/src/app /usr/src/app

# better-sqlite3をDebian環境用に再ビルド
# 公式イメージはAlpine Linux（musl libc）ベースだが、MDCはDebian（glibc）ベース
# そのため、ネイティブモジュールを再ビルドする必要がある
RUN ARCH=$(dpkg --print-architecture | sed 's/amd64/x64/') && \
    NODE_BIN="/usr/src/app/redisinsight/api/node_modules/better-sqlite3/prebuilds/linux-${ARCH}.node" && \
    ldd "${NODE_BIN}" > /tmp/better-sqlite3-ldd.txt && \
    cat /tmp/better-sqlite3-ldd.txt && \
    ! grep -q "libc.musl" /tmp/better-sqlite3-ldd.txt && \
    ! grep -q "not found" /tmp/better-sqlite3-ldd.txt && \
    rm -f /tmp/better-sqlite3-ldd.txt

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Stage 2.5: Extract modern binaries from official upstream images
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
FROM mikefarah/yq:4.44.1 AS yq-source
FROM duckdb/duckdb:1.0.0 AS duckdb-source

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Stage 3: Main MDC base image (dummy user mdc, host-independent)
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
FROM debian:bookworm AS mdc-base

ARG TARGETARCH
ARG PLAYWRIGHT_MCP_VERSION=0.0.75
ARG ALLURE_VERSION=2.32.2
ARG MINISERVE_VERSION=0.35.0

# ローカルのdebian.sourcesファイルをイメージ内にコピー
COPY .devcontainer/debian.sources /etc/apt/sources.list.d/debian.sources

# グループ衝突対応スクリプト（最末端の薄いステージでホスト由来 GID 適用に使う）
COPY .devcontainer/build/setup-group.sh /usr/local/bin/

# # sbt インストールのために公式レポジトリを追加したり
# RUN echo "deb https://repo.scala-sbt.org/scalasbt/debian all main" | tee /etc/apt/sources.list.d/sbt.list && \
#     echo "deb https://repo.scala-sbt.org/scalasbt/debian /" | tee /etc/apt/sources.list.d/sbt_old.list && \
#     curl -sL "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x99E82A75642AC823" | apt-key add && \
#     apt-get update && \
#     apt-get install -y sbt

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Step 1: Install prerequisites for adding apt repositories
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

RUN apt-get update \
    && apt-get install --no-install-recommends -y \
      curl \
      gnupg2 \
      lsb-release \
      ca-certificates \
      locales \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/*

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Step 2: Add Docker, GitHub CLI, and Google Cloud SDK repositories
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

RUN curl -fsSL https://download.docker.com/linux/debian/gpg | gpg --dearmor -o /usr/share/keyrings/docker-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/docker-archive-keyring.gpg] https://download.docker.com/linux/debian $(lsb_release -cs) stable" | tee /etc/apt/sources.list.d/docker.list > /dev/null \
    && curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg | dd of=/usr/share/keyrings/githubcli-archive-keyring.gpg \
    && chmod go+r /usr/share/keyrings/githubcli-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" | tee /etc/apt/sources.list.d/github-cli.list > /dev/null \
    && curl -fsSL https://packages.cloud.google.com/apt/doc/apt-key.gpg | gpg --dearmor -o /usr/share/keyrings/google-cloud.gpg \
    && echo "deb [signed-by=/usr/share/keyrings/google-cloud.gpg] https://packages.cloud.google.com/apt cloud-sdk main" | tee /etc/apt/sources.list.d/google-cloud-sdk.list > /dev/null


# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Step 3: Install main packages and perform setup
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

RUN apt-get update \
    && apt-get install --no-install-recommends -y \
      # autofs (for access-driven crypt mounts)
      autofs \
      # C/C++ build tools (for native module compilation)
      build-essential \
      # CLI for Docker and GitHub
      docker-ce-cli docker-compose-plugin gh \
      # Certificate utils
      libnss3-tools \
      # GUI/runtime deps for Claude Code History Viewer
      libgtk-3-0 libwebkit2gtk-4.1-0 \
      # Local E2E browser execution and VNC debugging
      chromium chromium-driver xvfb xauth x11vnc \
      # Network utils (bind9-dnsutils: dig, bsdextrautils: column)
      iputils-ping net-tools openssh-client lsof bind9-dnsutils \
      bsdextrautils \
      # jq
      jq \
      # Git
      git git-lfs \
      # Sudo
      sudo \
      # Editors and viewers
      vim \
      less \
      # Terminal multiplexer (for persistent AI agent sessions)
      tmux \
      # Basic tools
      procps \
      grep sed which tree ripgrep file logrotate \
      # Timezone data
      tzdata \
      # Archive tools
      zip unzip xz-utils \
      # peco
      peco \
      # redis
      redis-server redis-tools \
      # Process management: supervisord (PID 1)
      supervisor \
      # pandoc: Document converter (docx/pptx -> Markdown)
      pandoc \
      # poppler-utils: PDF text extraction (pdftotext)
      poppler-utils \
      # fonts: Liberation (OSS) and Morisawa BIZ UD fonts
      fonts-liberation \
      fonts-morisawa-bizud-gothic \
      fonts-morisawa-bizud-mincho \
      fontconfig \
      # libreoffice: Document converter (doc/ppt -> txt)
      libreoffice-writer \
      # pipx: Python application installer (for mise pipx: backend)
      pipx \
      # nginx: Web server and reverse proxy
      nginx \
      # bubblewrap: Linux sandbox backend for Codex
      bubblewrap \
      # fuse3: FUSE support for gocryptfs (crypt-mount)
      fuse3 \
      # socat: docker-host.sock -> docker.sock の境界プロキシ中継
      socat \
    # Clean up apt
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/*

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Japanese fonts (for Playwright headless browser rendering)
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
RUN mkdir -p /usr/share/fonts/truetype/noto && \
    curl -fL "https://github.com/notofonts/noto-cjk/raw/main/Sans/OTF/Japanese/NotoSansCJKjp-Regular.otf" \
    -o /usr/share/fonts/truetype/noto/NotoSansCJKjp-Regular.otf && \
    fc-cache -f

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Allure CLI (local E2E report generation)
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
RUN curl -fL "https://github.com/allure-framework/allure2/releases/download/${ALLURE_VERSION}/allure-${ALLURE_VERSION}.tgz" \
      -o /tmp/allure.tgz && \
    tar -xzf /tmp/allure.tgz -C /opt && \
    ln -s /opt/allure-${ALLURE_VERSION}/bin/allure /usr/local/bin/allure && \
    rm /tmp/allure.tgz

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# AWS Session Manager plugin
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
RUN PKG=$(case "${TARGETARCH}" in \
        "arm64") echo "ubuntu_arm64" ;; \
        "amd64") echo "ubuntu_64bit" ;; \
        *) echo "Unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac) && \
    curl -fL "https://s3.amazonaws.com/session-manager-downloads/plugin/latest/${PKG}/session-manager-plugin.deb" \
      -o /tmp/session-manager-plugin.deb && \
    dpkg -i /tmp/session-manager-plugin.deb && \
    rm -f /tmp/session-manager-plugin.deb && \
    session-manager-plugin --version

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# miniserve (static musl binary)
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
RUN ARCH=$(case "${TARGETARCH}" in \
        "arm64") echo "aarch64" ;; \
        "amd64") echo "x86_64" ;; \
        *) echo "Unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac) && \
    curl -fsSL -o /usr/local/bin/miniserve \
      "https://github.com/svenstaro/miniserve/releases/download/v${MINISERVE_VERSION}/miniserve-${MINISERVE_VERSION}-${ARCH}-unknown-linux-musl" && \
    chmod +x /usr/local/bin/miniserve && \
    miniserve --version

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# s6-overlay: PID 1 保護・プロセス監視
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

ARG S6_OVERLAY_VERSION=3.1.6.2
ADD https://github.com/just-containers/s6-overlay/releases/download/v${S6_OVERLAY_VERSION}/s6-overlay-noarch.tar.xz /tmp
RUN tar -C / -Jxpf /tmp/s6-overlay-noarch.tar.xz && \
    rm /tmp/s6-overlay-noarch.tar.xz

# アーキテクチャ別のバイナリ
RUN ARCH=$(case "${TARGETARCH}" in \
        "amd64") echo "x86_64" ;; \
        "arm64") echo "aarch64" ;; \
        *) echo "Unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac) && \
    curl -fL "https://github.com/just-containers/s6-overlay/releases/download/v${S6_OVERLAY_VERSION}/s6-overlay-${ARCH}.tar.xz" \
    -o /tmp/s6-overlay-arch.tar.xz && \
    tar -C / -Jxpf /tmp/s6-overlay-arch.tar.xz && \
    rm /tmp/s6-overlay-arch.tar.xz

# /etc/s6-rc ディレクトリを早期に作成
RUN mkdir -p /etc/s6-rc

# s6-rc サービス定義をコピー
# v10設計: supervisord, process-compose, docker-entrypoint を s6-overlay で管理
COPY .devcontainer/config/s6-rc.d/ /etc/s6-overlay/s6-rc.d/

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# s6-overlay configurations
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
ENV S6_CMD_WAIT_FOR_SERVICES_MAXTIME=60000

# cont-init.d 初期化スクリプトをコピー（mise環境設定等）
# s6-overlay v3 では oneshot サービスとしてディレクトリ構造が必要
COPY .devcontainer/config/cont-init.d/10-setup-mise-env/ /etc/s6-overlay/s6-rc.d/10-setup-mise-env/
# 実際のスクリプト本体を scripts/ にコピー
COPY --chmod=755 .devcontainer/config/cont-init.d/10-setup-mise-env.sh /etc/s6-overlay/scripts/10-setup-mise-env.sh
COPY --chmod=755 .devcontainer/config/s6-overlay/scripts/autofs-setup.sh /etc/s6-overlay/scripts/autofs-setup.sh
# user bundle に登録（空ファイルを作成）
RUN touch /etc/s6-overlay/s6-rc.d/user/contents.d/10-setup-mise-env

# s6-rc サービスの run スクリプトに実行権限を付与
# 注記: COPY 命令は権限を保持するはずだが、明示的に設定することで確実性を高める
RUN find /etc/s6-overlay/s6-rc.d -type f -name 'run' -exec chmod +x {} \;

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Process management: supervisord
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# デフォルト設定をコピー（フォールバック用）
COPY .devcontainer/config/supervisord/seed.conf /etc/supervisor/seed.conf

# ★★★ ユーザー作成前に検証するとエラーになるため、ここでは実行しない ★★★
# RUN echo "🔍 Validating default supervisord configuration..." && \
#     supervisord -c /etc/supervisor/seed.conf -t && \
#     echo "✅ Default supervisord configuration is valid"

# ★★★ supervisord検証について ★★★
# ビルド時に `supervisord -t` を実行すると、実際にsupervisordが起動して
# プロセスをspawnするため、ビルドがハングする問題が発生する。
# seed.confはフォールバック用の最小限設定であり、頻繁に変更されないため、
# 実行時エラーに任せる方針とする。

# 注記: supervisordが実際に読む設定は、起動のたびに /usr/local/bin/mdc-supervisord-config が選ぶ。
# 各自のリポジトリに workloads/supervisord/project.conf があれば旧来の形としてそれを使い、
# 無ければ /etc/supervisor/mdc-layered.conf（Feature の断片と各自の断片を重ねる）を使う。
# 選んだ設定へ /etc/supervisor/supervisord.conf をリンクする。
# 新しい設定ファイルと選ぶスクリプトは、キャッシュを保つため Dockerfile の末尾でコピーする。

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Nginx: Web server and reverse proxy for Process Compose Dashboard
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# 注記: Nginxプロセス管理設定は workloads/supervisord/project.conf に記載

# Remove default Nginx site
RUN rm -f /etc/nginx/sites-enabled/default

# Create directory for static HTML files (バインドマウント用)
RUN mkdir -p /var/www/process-compose-dashboard

# 注記: Nginx設定ファイルとHTMLファイルは workloads/process-compose-dashboard/ から
#       docker-compose.yml でバインドマウントされる
# ダミーファイル作成（log-forwarder のワイルドカード対策）
RUN mkdir -p /var/log/supervisor && \
    touch /var/log/supervisor/_keepalive.log

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# python
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# Create python symlink
RUN ln -s $(which python3) /usr/bin/python

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Atuin
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# Atuinのインストール（システム全体にインストール）
# setup.atuin.sh は対話プロンプト（AI/Daemon/sync等の [Y/n]）を出すようになり、
# TTY を持たない docker build 内では待ち状態のまま exit code 2 で失敗するため、
# GitHub Releases から固定バージョンの musl-static バイナリを直接取得する。
ARG ATUIN_VERSION=18.17.1
RUN ARCH=$(case "${TARGETARCH}" in \
        "amd64") echo "x86_64" ;; \
        "arm64") echo "aarch64" ;; \
        *) echo "Unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac) && \
    curl -fL "https://github.com/atuinsh/atuin/releases/download/v${ATUIN_VERSION}/atuin-${ARCH}-unknown-linux-musl.tar.gz" \
      -o /tmp/atuin.tar.gz && \
    tar -xzf /tmp/atuin.tar.gz -C /tmp && \
    mv "/tmp/atuin-${ARCH}-unknown-linux-musl/atuin" /usr/local/bin/atuin && \
    chmod +x /usr/local/bin/atuin && \
    rm -rf /tmp/atuin.tar.gz "/tmp/atuin-${ARCH}-unknown-linux-musl"

# Atuin init for interactive shells is configured in ~/.bashrc below

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Process management: process-compose
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# Install process-compose
ARG PROCESS_COMPOSE_VERSION=1.85.0
RUN ARCH=$(case "${TARGETARCH}" in \
        "amd64") echo "amd64" ;; \
        "arm64") echo "arm64" ;; \
        *) echo "Unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac) && \
    curl -fL "https://github.com/F1bonacc1/process-compose/releases/download/v${PROCESS_COMPOSE_VERSION}/process-compose_linux_${ARCH}.tar.gz" \
    -o /tmp/process-compose.tar.gz && \
    tar -xzf /tmp/process-compose.tar.gz -C /usr/local/bin && \
    chmod +x /usr/local/bin/process-compose && \
    rm /tmp/process-compose.tar.gz

# デフォルト設定をコピー（フォールバック用）
RUN mkdir -p /etc/process-compose
COPY .devcontainer/config/process-compose/seed.yaml /etc/process-compose/seed.yaml

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Editor: code server
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# Install code-server
RUN curl -fsSL https://code-server.dev/install.sh | sh

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Claude Code History Viewer
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# Install cchv-server globally. Runtime token is generated under the user's home
# when `cchv-server --serve --host 0.0.0.0 --port ${CLAUDE_HISTORY_VIEWER_PORT}` is started.
RUN curl -fsSL https://raw.githubusercontent.com/jhlee0409/claude-code-history-viewer/main/install-server.sh \
    | VERSION=v1.12.0 INSTALL_DIR=/usr/local/bin sh

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# RedisInsight: Redis GUI Tool (Web Server only)
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# 公式Dockerイメージからアプリケーションを抽出（マルチアーキテクチャ対応）
# - Stage 1 で redis/redisinsight:latest から /usr/src/app をコピー
# - Docker が自動的に現在のアーキテクチャ（amd64/arm64）に対応したイメージを選択
# - GUI依存関係不要（Webサーバーモードのみ）

# RedisInsightアプリケーションディレクトリを作成
RUN mkdir -p /usr/src/app

# Stage 2 (redisinsight-builder) から再ビルド済みのRedisInsightをコピー
COPY --from=redisinsight-builder /usr/src/app /usr/src/app

# データディレクトリを作成（設定・ログ保存用）
# RedisInsightは /data をデフォルトで使用
RUN mkdir -p /data

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Data aggregation tools for easily aggregating and analyzing ndjson and csv (e.g., with SQL)
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# DuckDBとxsvバイナリをシステム全体にインストール
# DuckDB CLI をコピー
COPY --from=duckdb-source /duckdb /usr/local/bin/duckdb
RUN chmod +x /usr/local/bin/duckdb && \
    # xsv をダウンロードして /usr/local/bin に配置 (amd64 のみ)
    if [ "${TARGETARCH}" = "amd64" ]; then \
        curl -fL -o /tmp/xsv.tar.gz https://github.com/BurntSushi/xsv/releases/download/0.13.0/xsv-0.13.0-x86_64-unknown-linux-musl.tar.gz && \
        cd /tmp && tar -zxf xsv.tar.gz && \
        mv xsv /usr/local/bin/ && \
        chmod +x /usr/local/bin/xsv && \
        rm -f /tmp/xsv.tar.gz; \
    fi

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Encryption tools: gocryptfs + age (for confidential directory management)
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# gocryptfs: FUSE-based transparent encryption
# age: Modern file encryption using GitHub SSH keys
# yq: YAML parser for user group expansion

# age のインストール
ARG AGE_VERSION=1.2.0
RUN ARCH=$(case "${TARGETARCH}" in \
        "amd64") echo "amd64" ;; \
        "arm64") echo "arm64" ;; \
        *) echo "Unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac) && \
    curl -fL -o /tmp/age.tar.gz "https://github.com/FiloSottile/age/releases/download/v${AGE_VERSION}/age-v${AGE_VERSION}-linux-${ARCH}.tar.gz" && \
    tar xzf /tmp/age.tar.gz -C /tmp/ && \
    mv /tmp/age/age /usr/local/bin/ && \
    mv /tmp/age/age-keygen /usr/local/bin/ && \
    chmod +x /usr/local/bin/age /usr/local/bin/age-keygen && \
    rm -rf /tmp/age /tmp/age.tar.gz

# gocryptfs のインストール
ARG GOCRYPTFS_VERSION=2.6.1
RUN ARCH=$(case "${TARGETARCH}" in \
        "amd64") echo "amd64" ;; \
        "arm64") echo "arm64" ;; \
        *) echo "Unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac) && \
    curl -fL -o /tmp/gocryptfs.tar.gz "https://github.com/rfjakob/gocryptfs/releases/download/v${GOCRYPTFS_VERSION}/gocryptfs_v${GOCRYPTFS_VERSION}_linux-static_${ARCH}.tar.gz" && \
    tar xzf /tmp/gocryptfs.tar.gz -C /tmp/ && \
    mv /tmp/gocryptfs /usr/local/bin/ && \
    ln -s /usr/local/bin/gocryptfs /usr/bin/gocryptfs && \
    chmod +x /usr/local/bin/gocryptfs && \
    rm -f /tmp/gocryptfs.tar.gz /tmp/gocryptfs.1

# yq のインストール
COPY --from=yq-source /usr/bin/yq /usr/local/bin/yq
RUN chmod +x /usr/local/bin/yq

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# This section is responsible for copying shell configuration files into the container.
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

#  外部化したシェル設定ファイルをコンテナにコピー
# このレイヤーは、コピー元のシェルスクリプトファイルが変更された場合にのみ無効化される
COPY .devcontainer/config/shell/.bash_profile /etc/skel/.bash_profile
COPY .devcontainer/config/shell/.bashrc_custom /etc/skel/.bashrc_custom
COPY .devcontainer/config/shell/env.sh /etc/skel/env.sh
COPY .devcontainer/config/shell/.profile /etc/skel/.profile
# 他のカスタムファイルがあればここに追加 (e.g. aliases.sh)
# COPY .devcontainer/config/shell/aliases.sh /etc/skel/.aliases.sh

#  メインの.bashrcからカスタム設定を読み込むように設定
# このRUN命令は静的な文字列を追記するだけなので、
# 直前のCOPYレイヤーがキャッシュされている限り、このレイヤーもキャッシュされる
RUN echo '\n# Load custom dev container configurations' >> /etc/skel/.bashrc && \
    echo '\n# Load custom functions and aliases' >> /etc/skel/.bashrc && \
    echo 'if [ -f ~/.bashrc_custom ]; then . ~/.bashrc_custom; fi' >> /etc/skel/.bashrc
    # echo 'if [ -f ~/.aliases.sh ]; then. ~/.aliases.sh; fi' >> /etc/skel/.bashrc

RUN echo "" >> /etc/skel/env.sh && \
    echo "# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" >> /etc/skel/env.sh && \
    echo "# ここから下は Dockerfile の ENV で設定されたものを追記" >> /etc/skel/env.sh && \
    echo "# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" >> /etc/skel/env.sh && \
    echo "" >> /etc/skel/env.sh

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# These sections are for organizing the Dockerfile into logical steps.
# Each section is clearly labeled to indicate its purpose.
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# Configure locales for Japanese support
RUN echo "en_US.UTF-8 UTF-8" >> /etc/locale.gen \
    && echo "ja_JP.UTF-8 UTF-8" >> /etc/locale.gen \
    && locale-gen

# Set locale environment variables
ENV LANG=en_US.UTF-8
ENV LANGUAGE=en_US:en
ENV LC_CTYPE=ja_JP.UTF-8

# Set timezone
ENV TZ=Asia/Tokyo

# Keep mise-installed tool binaries inside the Linux container boundary.
# The default data dir is ~/.local/share/mise, which can collide with a macOS
# host path when home or .local/share is bind-mounted into the DevContainer.
# The official mise Docker cookbook uses /mise for container-local data.
ENV MISE_DATA_DIR=/mise

# env.sh にも追記 ( Dockerfile の ENV が継承されない特殊環境用 ― 例: Claude Code VSCode Extension )
# このタイミングではまだスケルトン ( /etc/skel ) からコピーされていないので
RUN echo "export LANG=${LANG}" >> /etc/skel/env.sh && \
    echo "export LANGUAGE=${LANGUAGE}" >> /etc/skel/env.sh && \
    echo "export LC_CTYPE=${LC_CTYPE}" >> /etc/skel/env.sh && \
    echo "export TZ=${TZ}" >> /etc/skel/env.sh && \
    echo "export MISE_DATA_DIR=${MISE_DATA_DIR}" >> /etc/skel/env.sh

RUN echo "" >> /etc/skel/env.sh && \
    echo "# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" >> /etc/skel/env.sh && \
    echo "# ここから下は /home/\${UNAME}/env.sh, /root/env.sh それぞれ独立して Dockerfile の ENV で設定されたものが追記される" >> /etc/skel/env.sh && \
    echo "# ↑ /etc/skel/env.sh の内容が各ユーザーの env.sh にコピーされるため" >> /etc/skel/env.sh && \
    echo "# つまり、 USER で指定したものに応じた \${HOME}/env.sh に追記される" >> /etc/skel/env.sh && \
    echo "# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" >> /etc/skel/env.sh && \
    echo "" >> /etc/skel/env.sh

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# User and group setup
#   and sudoers
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# このタイミングで スケルトン (/etc/skel) からコピーされる

# User and group setup (dummy user mdc; remapped to host user in final stage)
ARG DUMMY_UID=10000
ARG DUMMY_GID=10000
ARG DUMMY_USER=mdc

RUN groupadd -r supervisor && \
    groupadd -r docker && \
    groupadd -g ${DUMMY_GID} ${DUMMY_USER} && \
    useradd -o -l -u ${DUMMY_UID} -g ${DUMMY_USER} -G supervisor,docker -m -s /bin/bash ${DUMMY_USER} && \
    mkdir -p /home/${DUMMY_USER}/repos /home/${DUMMY_USER}/.ccxray/logs /home/${DUMMY_USER}/workspace && \
    chown -R ${DUMMY_UID}:${DUMMY_GID} /home/${DUMMY_USER} && \
    echo "${DUMMY_USER} ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/mdc-user && \
    chmod 0440 /etc/sudoers.d/mdc-user

# root ユーザー用にも同様の設定を適用
# 既存ユーザー（root）には /etc/skel/ の内容が自動コピーされないため、明示的にコピー
# /etc/skel/.bashrc には既にカスタム設定の読み込みが含まれているため、そのままコピーするだけで良い
RUN cp /etc/skel/.bashrc_custom /root/.bashrc_custom && \
    cp /etc/skel/env.sh /root/env.sh && \
    cp /etc/skel/.bashrc /root/.bashrc

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# for mise
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# mise の tool binary / shim は OS 固有なので、ホストの ~/.local/share/mise
# と共有しないコンテナ専用ディレクトリに配置する。
RUN mkdir -p "${MISE_DATA_DIR}" && \
    chown -R ${DUMMY_UID}:${DUMMY_GID} "${MISE_DATA_DIR}"

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# for redis
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# Redis データディレクトリを作成（権限設定）
# /var/lib/redis: Redis の AOF ファイル保存先（redis.conf の dir で指定）
# Docker volume redis-data がこのディレクトリにマウントされる
RUN mkdir -p /var/lib/redis && \
    chown ${DUMMY_UID}:${DUMMY_GID} /var/lib/redis

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# for redisinsight
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# RedisInsight データディレクトリの権限設定
# /data: RedisInsight の設定・ログ保存先（デフォルト）
RUN chown -R ${DUMMY_UID}:${DUMMY_GID} /data /usr/src/app

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# docker buildx CLI plugin (コンテナ内 docker buildx history 用)
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
ARG DOCKER_BUILDX_VERSION=0.21.0
RUN ARCH=$(case "${TARGETARCH}" in \
        "amd64") echo "amd64" ;; \
        "arm64") echo "arm64" ;; \
        *) echo "Unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac) && \
    mkdir -p /usr/local/lib/docker/cli-plugins && \
    curl -fsSL -o /usr/local/lib/docker/cli-plugins/docker-buildx \
      "https://github.com/docker/buildx/releases/download/v${DOCKER_BUILDX_VERSION}/buildx-v${DOCKER_BUILDX_VERSION}.linux-${ARCH}" && \
    chmod +x /usr/local/lib/docker/cli-plugins/docker-buildx

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# [General user operations]
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# Switch to dummy user
USER ${DUMMY_USER}
WORKDIR /home/${DUMMY_USER}

# 一般ユーザーでインストールする系のコマンドにPATHを通す
ENV PATH="/home/mdc/.local/bin:${PATH}"
RUN echo 'export PATH="${HOME}/.local/bin:${PATH}"' >> /home/${DUMMY_USER}/env.sh

# Ensure bash-preexec is available for Atuin bash integration
RUN curl -fsSL https://raw.githubusercontent.com/rcaloras/bash-preexec/master/bash-preexec.sh -o ~/.bash_preexec

# claude code install
RUN curl -fsSL https://claude.ai/install.sh | bash


# sdkman のインストール
RUN curl -fsSL 'https://get.sdkman.io' | bash && \
    bash -c "source ~/.sdkman/bin/sdkman-init.sh && sdk install java 11.0.26-tem && sdk use java 11.0.26-tem && sdk default java 11.0.26-tem"
    # # cmak 3.0.0.6 のインストール
    # && rm -rf cmak && curl -sL https://github.com/yahoo/CMAK/releases/download/3.0.0.6/cmak-3.0.0.6.zip -o cmak.zip && unzip -o cmak.zip && rm cmak.zip && mv cmak-3.0.0.6 cmak

# ENTRYPOINT は非インタラクティブシェルとして実行され、通常はシェルの初期化ファイルを読み込みまない
# これにより、ログインシェルで bash を用いて bash シェルを手動で実行したときとは異なる環境になる
# そのため、 JAVA_HOME や PATH が .bashrc に設定されている場合、それらの設定が読み込まれない
# そのため、 ENTRYPOINT で環境変数を設定する
ENV JAVA_HOME=/home/mdc/.sdkman/candidates/java/current
ENV PATH=${JAVA_HOME}/bin:${PATH}
# env.sh にも追記 ( Dockerfile の ENV が継承されない特殊環境用 ― 例: Claude Code VSCode Extension )
RUN echo 'export JAVA_HOME="${HOME}/.sdkman/candidates/java/current"' >> /home/${DUMMY_USER}/env.sh && \
    echo 'export PATH="${JAVA_HOME}/bin:${PATH}"' >> /home/${DUMMY_USER}/env.sh

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# mise: Polyglot version manager (asdf + tfenv 統合)
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# - Node.js, Terraform, gcloud, Python を統一管理
# - .mise.toml による宣言的ツール管理
# - asdf互換プラグインをサポート

# Step 1: mise本体のインストール
# 注記: MISE_INSTALL_MUSL=1 で musl (静的リンク) バリアントを使用する。
# mise の標準 Linux バイナリは Ubuntu 24.04 (glibc 2.39) でビルドされており、
# debian:bookworm (glibc 2.36) では GLIBC_2.38/2.39 not found で実行不可。
# musl バリアントは静的リンクのため、ホスト glibc バージョンに依存しない。
# 注記: MISE_INSTALL_FROM_GITHUB=1 は維持する。mise.run はこれを指定しない場合、
# デフォルト配布先として mise.en.dev から tarball を取得するため
# （https://mise.run 本文の tarball_url 分岐を参照）、Docker build 中の
# 到達性問題を避けるために GitHub Releases から取得する既存方針を崩さない。
RUN curl -fsSL https://mise.run | MISE_INSTALL_FROM_GITHUB=1 MISE_INSTALL_MUSL=1 sh

# Step 2: .mise.toml と pyproject.toml をCOPYしてビルド時にツールをインストール
# 注記: これらのファイルは実行時に bind mount で上書きされる
# 理由1: ビルド時にツールをインストールすることで、イメージに焼き込む（再現性）
# 理由2: 実行時に bind mount されることで、.mise.toml / pyproject.toml の変更を即座に反映（柔軟性）
# pyproject.toml は provision-mise-runtime.sh の uv pip install --system . で使う
# COPY先は docker-compose.yml の working_dir と一致させる
# 重要: デフォルト値なし（MDC_REPO_ROOT は docker-compose.yml から必ず渡される）
COPY --chown=10000:10000 .mise.toml /home/mdc/workspace/.mise.toml
COPY --chown=10000:10000 pyproject.toml /home/mdc/workspace/pyproject.toml

# mise runtime を構成する操作は build 後にも再実行できるようにする。
# スクリプト修正時の Docker layer cache 破棄を抑えるため、実行直前に copy する。
COPY --chmod=755 .devcontainer/build/provision-mise-runtime.sh /usr/local/bin/provision-mise-runtime.sh

# Step 3: ビルド時にツールをインストール
WORKDIR /home/mdc/workspace
RUN MDC_REPO_ROOT=workspace MDC_COMPOSE_PROJECT_NAME=mdc-base provision-mise-runtime.sh && \
    rm -rf /home/mdc/workspace /home/mdc/.mise.toml /home/mdc/pyproject.toml \
      /home/mdc/.local/state/mise/tracked-configs \
      /home/mdc/.local/state/mise/trusted-configs
WORKDIR /home/mdc

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Port Allocation
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# 4000番台: MDC Infrastructure ports
# 8000番台: Application ports
#
# ⚠️ 重要: docker-compose.yml の ports セクションと同期すること
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# 4000番台: MDC Infrastructure (always open)
ENV STATIC_FILE_SERVER_PORT=4001
ENV CODE_SERVER_PORT=4035
ENV SUPERVISORD_PORT=4222
ENV PROCESS_COMPOSE_PORT=4040
ENV PROCESS_COMPOSE_DASHBOARD_PORT=4802

# 4000番台: MDC Infrastructure (optional)
ENV CLAUDE_HISTORY_VIEWER_PORT=4012
ENV CCXRAY_DASHBOARD_PORT=4028
ENV DIFIT_PORT=4025
ENV REDISINSIGHT_PORT=4803
ENV ELK_ELASTICSEARCH_PORT=4026
ENV ELK_KIBANA_PORT=4002
ENV ELK_LOGSTASH_BEATS_PORT=4004

# 9000番台: Private services (container-internal only)
ENV PLAYWRIGHT_MCP_VERSION=${PLAYWRIGHT_MCP_VERSION}
# ccxray 本体は publish しない。ホストのブラウザからは nginx (4028) 経由で開く。
# ccxray は loopback 以外に X-Ccxray-Auth を要求し、ブラウザは付けられないためである。
ENV CCXRAY_PORT=9002

RUN echo "export CLAUDE_HISTORY_VIEWER_PORT=4012" >> /home/${DUMMY_USER}/env.sh && \
    echo "export CCXRAY_DASHBOARD_PORT=${CCXRAY_DASHBOARD_PORT}" >> /home/${DUMMY_USER}/env.sh && \
    echo "export CCXRAY_PORT=${CCXRAY_PORT}" >> /home/${DUMMY_USER}/env.sh && \
    echo "export STATIC_FILE_SERVER_PORT=4001" >> /home/${DUMMY_USER}/env.sh && \
    echo "export CODE_SERVER_PORT=4035" >> /home/${DUMMY_USER}/env.sh && \
    echo "export SUPERVISORD_PORT=4222" >> /home/${DUMMY_USER}/env.sh && \
    echo "export PROCESS_COMPOSE_PORT=4040" >> /home/${DUMMY_USER}/env.sh && \
    echo "export DIFIT_PORT=4025" >> /home/${DUMMY_USER}/env.sh && \
    echo "export PROCESS_COMPOSE_DASHBOARD_PORT=4802" >> /home/${DUMMY_USER}/env.sh && \
    echo "export REDISINSIGHT_PORT=4803" >> /home/${DUMMY_USER}/env.sh && \
    echo "export ELK_ELASTICSEARCH_PORT=4026" >> /home/${DUMMY_USER}/env.sh && \
    echo "export ELK_KIBANA_PORT=4002" >> /home/${DUMMY_USER}/env.sh && \
    echo "export ELK_LOGSTASH_BEATS_PORT=4004" >> /home/${DUMMY_USER}/env.sh && \
    echo "export PLAYWRIGHT_MCP_VERSION=${PLAYWRIGHT_MCP_VERSION}" >> /home/${DUMMY_USER}/env.sh

# EXPOSE (docker-compose.yml の ports セクションと対応)
# 4000番台: Infrastructure
EXPOSE $STATIC_FILE_SERVER_PORT
EXPOSE $CODE_SERVER_PORT
EXPOSE $SUPERVISORD_PORT
EXPOSE $PROCESS_COMPOSE_PORT
EXPOSE $CLAUDE_HISTORY_VIEWER_PORT
EXPOSE $CCXRAY_DASHBOARD_PORT
EXPOSE $DIFIT_PORT
EXPOSE $REDISINSIGHT_PORT
EXPOSE $PROCESS_COMPOSE_DASHBOARD_PORT
# 4000番台: ELK Receiver (optional)
EXPOSE $ELK_ELASTICSEARCH_PORT
EXPOSE $ELK_KIBANA_PORT
EXPOSE $ELK_LOGSTASH_BEATS_PORT
# 9000番台: Private services は external publish しないため EXPOSE しない

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# <Root User operations again>
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Entrypoint & CMD
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

USER root
# ユーザー切り替え前に実行する必要があるため、rootユーザーで実行する
# ENTRYPOINTスクリプトをコピー
COPY .devcontainer/build/docker-entrypoint.sh /usr/local/bin/
RUN chmod +x /usr/local/bin/docker-entrypoint.sh

# デバッグモード用ENTRYPOINTスクリプトをコピー
COPY .devcontainer/build/debug-entrypoint.sh /usr/local/bin/
RUN chmod +x /usr/local/bin/debug-entrypoint.sh

# ENTRYPOINTを最後に設定（ユーザー切り替え後）
# これにより、コンテナ起動時のデフォルトユーザーが <一般ユーザー> になる
ENTRYPOINT ["/init"]
# s6-overlay を PID 1 として起動（/init）
# v10設計: s6-overlay が以下のサービスを管理
#   - docker-entrypoint (oneshot): 初期化処理（Phase 1-5）
#   - docker-sock-proxy (longrun): docker-host.sock -> docker.sock の境界プロキシ中継
#   - supervisord (longrun): code-server等のプロセス管理
#   - process-compose (longrun): TUIプロセス管理

# 一般ユーザーに切り替え
# USER ${UNAME}
# WORKDIR /home/${UNAME}

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# autofs wrapper and configuration
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
COPY .devcontainer/config/autofs/mount.gocryptfs /sbin/mount.gocryptfs
RUN chmod +x /sbin/mount.gocryptfs \
    && echo "/- /etc/auto.crypt-direct --timeout=300" >> /etc/auto.master

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Contract 1: places where Features and users plug services in
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# /etc/mdc/contract は、このベースイメージと Dev Container Feature の約束の版（整数）。
# Feature の install.sh は、必要な版より低いベースではビルドを止める。
# 置き場所など、約束を壊す変更をするときに版を上げる。
#
# 契約 1 の約束:
#   - Feature が置く断片
#       /etc/supervisor/features.d/*.conf      supervisord のサービス
#       /etc/supervisor/safe.d/*.conf          supervisord の安全モードで動かすサービス
#       /etc/process-compose/features.d/*.yaml process-compose のプロセス
#       /etc/s6-overlay/s6-rc.d/<name>/ と user/contents.d/<name>
#                                              s6 のサービス（root で動かす常駐・初期化）。
#                                              依存先に使えるベースのサービスは
#                                              docker-entrypoint（初期化の oneshot）
#   - 各自のリポジトリに置く断片（Feature の断片の後に重なる）
#       workloads/supervisord/conf.d/*.conf
#       workloads/process-compose/*.yaml
COPY .devcontainer/config/supervisord/layered.conf /etc/supervisor/mdc-layered.conf
COPY .devcontainer/config/supervisord/safe.conf /etc/supervisor/mdc-safe.conf
COPY --chmod=755 .devcontainer/build/mdc-supervisord-config .devcontainer/build/mdc-process-compose-files /usr/local/bin/
RUN mkdir -p /etc/supervisor/features.d /etc/supervisor/safe.d /etc/process-compose/features.d /etc/mdc \
    && echo 1 > /etc/mdc/contract
