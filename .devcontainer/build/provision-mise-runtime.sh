#!/usr/bin/env bash
set -euo pipefail

: "${PLAYWRIGHT_MCP_VERSION:=0.0.75}"
# ccxray は Claude Code の全 request が通る経路に入る。version が黙って上がると
# 影響範囲が全 session に及ぶため、playwright-mcp と同じく pin する。
: "${CCXRAY_VERSION:=2.3.1}"

USER_HOME="$(getent passwd "$(id -u)" | cut -d: -f6 || true)"

if [ "$(id -u)" -eq 0 ]; then
  echo "ERROR: provision-mise-runtime.sh は MDC の通常ユーザーで実行してください。" >&2
  echo "root で実行すると /root 側の mise config/state を更新してしまいます。" >&2
  exit 1
fi

if [ -z "${USER_HOME}" ] || [ ! -d "${USER_HOME}" ]; then
  echo "ERROR: 実行ユーザーの home directory を特定できません。" >&2
  exit 1
fi

: "${MISE_DATA_DIR:=/mise}"

if [ -z "${MDC_REPO_ROOT:-}" ]; then
  echo "ERROR: MDC_REPO_ROOT が未設定です。" >&2
  echo "MDC repository root を特定できないため、provision-mise-runtime.sh を実行できません。" >&2
  exit 1
fi

if [ -z "${MDC_COMPOSE_PROJECT_NAME:-}" ]; then
  echo "ERROR: MDC_COMPOSE_PROJECT_NAME が未設定です。" >&2
  echo "mise 関連 volume の復旧コマンドを正しく表示できないため、provision-mise-runtime.sh を実行できません。" >&2
  exit 1
fi

# mise install は current directory から .mise.toml を探索するため、呼び出し元に依存させない
export HOME="${USER_HOME}"
WORKSPACE_DIR="${HOME}/${MDC_REPO_ROOT}"

if [ ! -d "${WORKSPACE_DIR}" ]; then
  echo "ERROR: MDC repository root が存在しません: ${WORKSPACE_DIR}" >&2
  exit 1
fi

cd "${WORKSPACE_DIR}"

ensure_workspace_symlink() {
  local source_path="${1}"
  local link_path="${2}"

  if [ ! -e "${source_path}" ]; then
    echo "ERROR: symlink source が存在しません: ${source_path}" >&2
    exit 1
  fi

  if [ -L "${link_path}" ] && [ "$(readlink "${link_path}")" = "${source_path}" ]; then
    return
  fi

  if [ -e "${link_path}" ] || [ -L "${link_path}" ]; then
    rm -rf "${link_path}"
  fi
  ln -sf "${source_path}" "${link_path}"
}

ensure_writable_dir() {
  local dir="${1}"
  local quoted_dir

  sudo mkdir -p "${dir}"
  sudo chown -R "$(id -u):$(id -g)" "${dir}"
  printf -v quoted_dir "%q" "${dir}"

  if ! touch "${dir}/.mise-write-check" 2>/dev/null; then
    echo "ERROR: ${dir} に $(id -un) で書き込めません。" >&2
    echo "まず DevContainer 内の通常ユーザーで次を実行してください。" >&2
    cat >&2 <<EOF
sudo chown -R $(id -u):$(id -g) ${quoted_dir}
provision-mise-runtime.sh

それでも失敗する場合は、ホスト側の MDC repository root で mise 関連 volume だけを作り直してください。
docker compose -f .devcontainer/docker-compose.yml down
docker volume rm \\
  ${MDC_COMPOSE_PROJECT_NAME}_mise-data \\
  ${MDC_COMPOSE_PROJECT_NAME}_mise-config \\
  ${MDC_COMPOSE_PROJECT_NAME}_mise-state

その後、VS Code で Dev Containers: Rebuild Container を実行してください。
EOF
    exit 1
  fi
  rm -f "${dir}/.mise-write-check"
}

ensure_writable_parent_dir() {
  local dir="${1}"
  local quoted_dir

  sudo mkdir -p "${dir}"
  sudo chown "$(id -u):$(id -g)" "${dir}"
  printf -v quoted_dir "%q" "${dir}"

  if ! touch "${dir}/.mise-write-check" 2>/dev/null; then
    echo "ERROR: ${dir} に $(id -un) で書き込めません。" >&2
    echo "まず DevContainer 内の通常ユーザーで次を実行してください。" >&2
    cat >&2 <<EOF
sudo chown $(id -u):$(id -g) ${quoted_dir}
provision-mise-runtime.sh
EOF
    exit 1
  fi
  rm -f "${dir}/.mise-write-check"
}

ensure_workspace_symlink "${WORKSPACE_DIR}/.mise.toml" "${HOME}/.mise.toml"
ensure_workspace_symlink "${WORKSPACE_DIR}/pyproject.toml" "${HOME}/pyproject.toml"

# gcloud install script は ~/.config/gcloud を作るため、mise 専用 volume
# だけでなく XDG の親ディレクトリ自体も通常ユーザーで書ける必要がある。
ensure_writable_parent_dir "${HOME}/.config"
ensure_writable_parent_dir "${HOME}/.local/state"

ensure_writable_dir "${MISE_DATA_DIR}"
ensure_writable_dir "${HOME}/.config/mise"
ensure_writable_dir "${HOME}/.local/state/mise"

export MISE_DATA_DIR
export MISE_PYTHON_GITHUB_ATTESTATIONS="${MISE_PYTHON_GITHUB_ATTESTATIONS:-false}"
export MISE_NODE_VERIFY="${MISE_NODE_VERIFY:-0}"
export MISE_NODE_GPG_VERIFY="${MISE_NODE_GPG_VERIFY:-0}"

mise settings set idiomatic_version_file_enable_tools node
mise settings set idiomatic_version_file_enable_tools python
mise settings set idiomatic_version_file_enable_tools terraform

mise trust --all
mise install --verbose

mise exec -- uv pip install --system .
mise exec -- uv tool install --force webssh
mise exec -- uv tool install --force csvkit
mise exec -- uv tool install --force visidata

mise exec -- npm install -g @google/gemini-cli
mise exec -- npm install -g difit
mise exec -- npm install -g dotenv-cli
mise exec -- npm install -g "@playwright/mcp@${PLAYWRIGHT_MCP_VERSION}"
mise exec -- npm install -g @openai/codex
mise exec -- npm install -g "ccxray@${CCXRAY_VERSION}"
mise reshim
mise exec -- playwright-mcp install-browser chrome-for-testing --with-deps

# ビルド時のダウンロードキャッシュを削除し、イメージおよび copy-up 対象を削減する
rm -rf \
  "${HOME}/.npm" \
  "${HOME}/.cache/uv" \
  "${HOME}/.cache/mise" \
  "${HOME}/.cache/node-gyp" \
  "${HOME}/.config/gcloud/logs"
