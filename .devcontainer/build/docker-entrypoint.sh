#!/usr/bin/env bash

echo "=== docker-entrypoint.sh STARTED at $(date) ===" >&2

set -euo pipefail

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Phase 0: 環境変数の読み込み
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# s6-overlay が配置した環境変数を読み込む
if [ -d /run/s6/container_environment ]; then
  for file in /run/s6/container_environment/*; do
    if [ -f "$file" ]; then
      varname="$(basename "$file")"
      # Skip invalid variable names (must match [a-zA-Z_][a-zA-Z0-9_]*)
      case "$varname" in
        [a-zA-Z_]*[a-zA-Z0-9_]|[a-zA-Z_])
          export "${varname}=$(cat "$file")"
          ;;
        *)
          echo "⚠️  Skipping invalid environment variable name: $varname" >&2
          ;;
      esac
    fi
  done
fi

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "🔧 Docker Entrypoint: Initializing container"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Phase 1: パーミッション修正
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

echo ""
echo "📁 Phase 1: Fixing permissions for mounted config volumes..."
# List of common config files and directories to fix ownership on
CONFIG_ITEMS=(
  ~/.config
  ~/.local
  ~/.git
  ~/.ssh
  ~/.aws
  ~/.claude
  ~/.claude.json
  ~/.cursor
  ~/.bash_history
  ~/.gitconfig
)
for item in "${CONFIG_ITEMS[@]}"; do
  # Check if the file or directory exists before changing ownership
  if [ -e "$item" ]; then
    echo "  Updating ownership for $item"
    chown -R ${UNAME}:${GNAME} "$item"
  fi
done
echo "✅ Permissions fixed."

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Phase 1.5: repos/ ディレクトリの所有権修正
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

echo ""
echo "📁 Phase 1.5: Fixing repos/ directory ownership..."

REPOS_PATH="/home/${UNAME}/repos"
LEGACY_REPOS_PATH="/home/${UNAME}/repos-legacy"

# repos-legacy は Docker volume なので再帰的に直してよい。
# repos/ はホストの共有ディレクトリが bind mount される場合があるため、再帰的に触らない。
if [ -d "${LEGACY_REPOS_PATH}" ]; then
  CURRENT_OWNER=$(stat -c '%U' "${LEGACY_REPOS_PATH}" 2>/dev/null || echo "unknown")
  echo "  ${LEGACY_REPOS_PATH} current owner: ${CURRENT_OWNER}"
  if [ "${CURRENT_OWNER}" = "root" ]; then
    chown -R ${UNAME}:${GNAME} "${LEGACY_REPOS_PATH}"
    echo "  ✅ ${LEGACY_REPOS_PATH} ownership updated"
  else
    echo "  ✅ ${LEGACY_REPOS_PATH} ownership is correct"
  fi
else
  echo "  ⚠️  ${LEGACY_REPOS_PATH} not found (skipped)"
fi

if [ -d "${REPOS_PATH}" ]; then
  CURRENT_OWNER=$(stat -c '%U' "${REPOS_PATH}" 2>/dev/null || echo "unknown")
  if [ "${CURRENT_OWNER}" = "root" ]; then
    chown ${UNAME}:${GNAME} "${REPOS_PATH}"
    echo "  ✅ ${REPOS_PATH} ownership updated (non-recursive)"
  else
    echo "  ✅ ${REPOS_PATH} ownership is correct"
  fi
fi

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Phase 1.5.0: 共有リポジトリマウントの整合
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# ホストと同じ絶対パスで bind mount したリポジトリを、~/repos/<name> からも辿れるようにする。
# 依存ディレクトリを上書きしている named volume は空・root 所有で作られるため所有権を直す。
#
# 生成元: .devcontainer/host-scripts/generate-repos-mounts.sh

echo ""
echo "📁 Phase 1.5.0: Wiring shared repository mounts..."

REPOS_MOUNTS_JSON="/home/${UNAME}/${MDC_REPO_ROOT}/.devcontainer/tmp/repos-mounts.json"

# /proc/self/mountinfo の mount point 列を見て、実際に mount されているかを判定する。
# named volume の mount に失敗した状態で chown -R すると、ホスト側の実体を書き換えてしまう。
is_mountpoint() {
  awk -v target="$1" '$5 == target { found = 1 } END { exit found ? 0 : 1 }' /proc/self/mountinfo
}

if [ ! -f "${REPOS_MOUNTS_JSON}" ]; then
  echo "  ⚠️  ${REPOS_MOUNTS_JSON} not found"
  echo "     ホスト側で ./.devcontainer/host-scripts/setup.sh を実行してから rebuild してください"
else
  # 依存ディレクトリ用 named volume の所有権
  while IFS= read -r masked; do
    [ -n "${masked}" ] || continue
    if [ ! -d "${masked}" ]; then
      echo "  ⚠️  masked path not found: ${masked}"
      continue
    fi
    if ! is_mountpoint "${masked}"; then
      echo "  ❌ masked path is NOT a mount point: ${masked}"
      echo "     named volume が当たっていません。ホスト側の実体を壊さないよう所有権変更を見送ります。"
      continue
    fi
    MASK_OWNER=$(stat -c '%U' "${masked}" 2>/dev/null || echo "unknown")
    if [ "${MASK_OWNER}" = "root" ]; then
      chown -R ${UNAME}:${GNAME} "${masked}"
      echo "  🔧 chown ${masked}"
    fi
  done < <(jq -r '.masked[]?.path' "${REPOS_MOUNTS_JSON}")

  # mount root 自体の別名 symlink。
  # bind mount 先はホストの絶対パスなので、ホスト HOME がコンテナ HOME と違う環境（Mac の
  # /Users/<user>）では、コンテナ内の ~/<name> に何も無い状態になる。~/worktrees のように
  # パスを決め打ちしている運用が、そのままコンテナ書き込みレイヤへ落ちるのを防ぐ。
  while IFS=$'\t' read -r alias_path root_path; do
    [ -n "${alias_path}" ] && [ "${alias_path}" != "null" ] || continue
    [ -d "${root_path}" ] || continue
    if [ -L "${alias_path}" ]; then
      if [ "$(readlink "${alias_path}")" = "${root_path}" ]; then
        continue
      fi
    elif [ -d "${alias_path}" ]; then
      # 空なら symlink へ置き換える。中身があるなら利用者のデータなので触らない。
      if [ -n "$(ls -A "${alias_path}" 2>/dev/null)" ]; then
        echo "  ⚠️  skip alias '${alias_path}': 実体が既にあります (-> ${root_path} を張れません)"
        continue
      fi
      rmdir "${alias_path}" 2>/dev/null || true
    elif [ -e "${alias_path}" ]; then
      echo "  ⚠️  skip alias '${alias_path}': ファイルが既にあります"
      continue
    fi
    mkdir -p "$(dirname "${alias_path}")"
    ln -sfn "${root_path}" "${alias_path}"
    chown -h ${UNAME}:${GNAME} "${alias_path}"
    echo "  🔗 ${alias_path} -> ${root_path}"
  done < <(jq -r '.roots[]? | select(.home_link != null and .home_link != "") | [.home_link, .path] | @tsv' "${REPOS_MOUNTS_JSON}")

  # ~/repos は全リポジトリを1か所から辿るための集約ビュー。実体の置き場ではない。
  # 中身は symlink だけなので、毎起動で張り直してよい。
  # 利用者が clone 直後に手で実行するスクリプトと同じものを使う。起動時と手動実行で
  # 挙動が食い違わないよう、張り直しの実装は refresh-repos-links.sh 1 か所だけに置く。
  REFRESH_REPOS_LINKS="/home/${UNAME}/${MDC_REPO_ROOT}/.devcontainer/build/refresh-repos-links.sh"
  if [ ! -f "${REFRESH_REPOS_LINKS}" ]; then
    echo "  ⚠️  ${REFRESH_REPOS_LINKS} が見つかりません（~/repos の張り直しを見送りました）"
  elif UNAME="${UNAME}" GNAME="${GNAME}" MDC_REPOS_MOUNTS_JSON="${REPOS_MOUNTS_JSON}" \
    bash "${REFRESH_REPOS_LINKS}"; then
    echo "  ✅ Shared repository mounts wired"
  else
    # 共有 root 自体は mount 済みなので、起動は止めない。
    echo "  ⚠️  ~/repos の張り直しに失敗しました。共有 root へは元のパスで辿れます。"
  fi
fi

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Phase 1.5.1: /mise named volume 所有権合わせ & mise設定ファイル調整
#      /home/${UNAME}/.mise.toml -symlink-> <MDC_REPO_ROOT>/.mise.toml
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

echo ""
echo "📁 Phase 1.5.1: Fixing /mise ownership and .mise.toml symlinks..."

MISE_DIR="${MISE_DATA_DIR:-/mise}"
if [ -d "${MISE_DIR}" ]; then
  CURRENT_MISE_OWNER=$(stat -c '%u:%g' "${MISE_DIR}" 2>/dev/null || echo "unknown")
  TARGET_MISE_OWNER="$(id -u "${UNAME}"):$(id -g "${UNAME}")"
  if [ "${CURRENT_MISE_OWNER}" != "${TARGET_MISE_OWNER}" ]; then
    echo "  🔧 Updating ownership for ${MISE_DIR} (${CURRENT_MISE_OWNER} -> ${TARGET_MISE_OWNER})"
    chown -R "${UNAME}:${GNAME}" "${MISE_DIR}"
    echo "  ✅ ${MISE_DIR} ownership updated"
  else
    echo "  ✅ ${MISE_DIR} ownership is correct (${TARGET_MISE_OWNER})"
  fi

  # mdc-base ビルド時の /mise/shims/* が /home/mdc/.local/bin/mise を指すため、
  # 実ユーザー ${UNAME} のパスへ張り替える（初回のみ書き換わり、2 回目以降は no-op）
  if [ "${UNAME}" != "mdc" ] && [ -d "${MISE_DIR}/shims" ]; then
    REWRITTEN_SHIMS=0
    while IFS= read -r shim; do
      target="$(readlink "${shim}")"
      case "${target}" in
        /home/mdc/*)
          ln -sfn "/home/${UNAME}/${target#/home/mdc/}" "${shim}"
          chown -h "${UNAME}:${GNAME}" "${shim}"
          REWRITTEN_SHIMS=$((REWRITTEN_SHIMS + 1))
          ;;
      esac
    done < <(find "${MISE_DIR}/shims" -maxdepth 1 -type l)
    if [ "${REWRITTEN_SHIMS}" -gt 0 ]; then
      echo "  ✅ Rewrote ${REWRITTEN_SHIMS} mise shim symlinks to /home/${UNAME}"
    fi
  fi
fi

# mise の設定ファイルをシンボリックリンクで設定

MISE_CONFIG_PATH="/home/${UNAME}/${MDC_REPO_ROOT}/.mise.toml"

MISE_CONFIG_SYMLINK_PATH="/home/${UNAME}/.mise.toml"
if [ ! -L "${MISE_CONFIG_SYMLINK_PATH}" ]; then
  # シンボリックリンクでない場合
  if [ -e "${MISE_CONFIG_SYMLINK_PATH}" ]; then
    # 通常のディレクトリまたはファイルが既に存在する場合
    echo "  ⚠️  ${MISE_CONFIG_SYMLINK_PATH} exists as a regular file/directory"
    echo "  🔧 Removing and creating symlink..."
    rm -rf "${MISE_CONFIG_SYMLINK_PATH}"
  fi
  echo "  🔗 Creating symlink: ${MISE_CONFIG_SYMLINK_PATH} -> ${MISE_CONFIG_PATH}"
  ln -sf "${MISE_CONFIG_PATH}" "${MISE_CONFIG_SYMLINK_PATH}"
  echo "  ✅ Symlink created successfully"
else
  # シンボリックリンクの向き先を確認
  CURRENT_TARGET=$(readlink "${MISE_CONFIG_SYMLINK_PATH}")
  if [ "${CURRENT_TARGET}" != "${MISE_CONFIG_PATH}" ]; then
    echo "  🔗 Updating symlink: ${MISE_CONFIG_SYMLINK_PATH} -> ${MISE_CONFIG_PATH}"
    ln -sf "${MISE_CONFIG_PATH}" "${MISE_CONFIG_SYMLINK_PATH}"
    echo "  ✅ Symlink updated"
  else
    echo "  ✅ Symlink already correct: ${MISE_CONFIG_SYMLINK_PATH} -> ${MISE_CONFIG_PATH}"
  fi
fi

# リンク自体のオーナーを変えるには -h
chown -h ${UNAME}:${GNAME} "${MISE_CONFIG_SYMLINK_PATH}"

# シンボリックリンク /home/${UNAME}/.mise.toml を trust する（supervisord 配下から shim 経由で起動するツール向け）
if [ -e "${MISE_CONFIG_SYMLINK_PATH}" ]; then
  timeout 15 su - "${UNAME}" -c "mise trust '${MISE_CONFIG_SYMLINK_PATH}'" >/dev/null 2>&1 || \
    echo "  ⚠️  mise trust ${MISE_CONFIG_SYMLINK_PATH} failed (continuing)"
fi

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Phase 1.5.2: python(uv)設定ファイル調整
#      /home/${UNAME}/pyproject.toml -symlink-> <MDC_REPO_ROOT>/pyproject.toml
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# python(uv) の設定ファイルをシンボリックリンクで設定

echo ""
echo "📁 Phase 1.5.2: Fixing pyproject.toml file ownership and symlinks..."

PYPJ_CONFIG_PATH="/home/${UNAME}/${MDC_REPO_ROOT}/pyproject.toml"

PYPJ_CONFIG_SYMLINK_PATH="/home/${UNAME}/pyproject.toml"

if [ ! -L "${PYPJ_CONFIG_SYMLINK_PATH}" ]; then
  # シンボリックリンクでない場合
  if [ -e "${PYPJ_CONFIG_SYMLINK_PATH}" ]; then
    # 通常のディレクトリまたはファイルが既に存在する場合
    echo "  ⚠️  ${PYPJ_CONFIG_SYMLINK_PATH} exists as a regular file/directory"
    echo "  🔧 Removing and creating symlink..."
    rm -rf "${PYPJ_CONFIG_SYMLINK_PATH}"
  fi
  echo "  🔗 Creating symlink: ${PYPJ_CONFIG_SYMLINK_PATH} -> ${PYPJ_CONFIG_PATH}"
  ln -sf "${PYPJ_CONFIG_PATH}" "${PYPJ_CONFIG_SYMLINK_PATH}"
  echo "  ✅ Symlink created successfully"
else
  # シンボリックリンクの向き先を確認
  CURRENT_TARGET=$(readlink "${PYPJ_CONFIG_SYMLINK_PATH}")
  if [ "${CURRENT_TARGET}" != "${PYPJ_CONFIG_PATH}" ]; then
    echo "  🔗 Updating symlink: ${PYPJ_CONFIG_SYMLINK_PATH} -> ${PYPJ_CONFIG_PATH}"
    ln -sf "${PYPJ_CONFIG_PATH}" "${PYPJ_CONFIG_SYMLINK_PATH}"
    echo "  ✅ Symlink updated"
  else
    echo "  ✅ Symlink already correct: ${PYPJ_CONFIG_SYMLINK_PATH} -> ${PYPJ_CONFIG_PATH}"
  fi
fi

# リンク自体のオーナーを変えるには -h
chown -h ${UNAME}:${GNAME} "${PYPJ_CONFIG_SYMLINK_PATH}"


# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Phase 2: supervisord設定ファイルの検証とフォールバック
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

echo ""
echo "🔍 Phase 2: Validating supervisord configuration..."

UNAME=${UNAME:-$(whoami)}
MDC_REPO_ROOT=${MDC_REPO_ROOT}

PROJECT_CONF="/home/${UNAME}/${MDC_REPO_ROOT}/workloads/supervisord/project.conf"
SEED_CONF="/etc/supervisor/seed.conf"
TARGET_CONF="/etc/supervisor/supervisord.conf"

if [ -f "${PROJECT_CONF}" ]; then
  echo "  ✅ Found: ${PROJECT_CONF}"

  rm -f "${TARGET_CONF}"
  ln -sf "${PROJECT_CONF}" "${TARGET_CONF}"

  # 設定ファイルの基本的な構文チェック（静的検証）
  if grep -q "\[supervisord\]" "${PROJECT_CONF}" && grep -q "\[supervisorctl\]" "${PROJECT_CONF}"; then
    echo "  ✅ project.conf appears valid"
  else
    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "⚠️   WARNING: SUPERVISORD FALLBACK MODE"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
    echo "workloads/supervisord/project.conf validation failed."
    echo "Using seed config (code-server only)."
    echo ""
    echo "To fix and reload:"
    echo "  1. Fix: workloads/supervisord/project.conf"
    echo "  2. Restart: s6-svc -t /run/service/supervisord"
    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    ln -sf "${SEED_CONF}" "${TARGET_CONF}"
  fi
else
  echo ""
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo "⚠️   WARNING: SUPERVISORD FALLBACK MODE"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo ""
  echo "workloads/supervisord/project.conf not found."
  echo "Using seed config (code-server only)."
  echo ""
  echo "To create and load:"
  echo "  1. Create: workloads/supervisord/project.conf"
  echo "  2. Restart: s6-svc -t /run/service/supervisord"
  echo ""
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo ""

  ln -sf "${SEED_CONF}" "${TARGET_CONF}"
fi

echo "  Using config: ${TARGET_CONF}"

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Phase 3: process-compose設定ファイルの検証とフォールバック
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

echo ""
echo "🔍 Phase 3: Validating process-compose configuration..."

UNAME=${UNAME:-$(whoami)}
MDC_REPO_ROOT=${MDC_REPO_ROOT}

PROJECT_YAML="/home/${UNAME}/${MDC_REPO_ROOT}/workloads/process-compose/project.yaml"
SEED_YAML="/etc/process-compose/seed.yaml"
TARGET_YAML="/etc/process-compose/process-compose.yaml"

if [ -f "${PROJECT_YAML}" ]; then
    echo "  ✅ Found: ${PROJECT_YAML}"

    mkdir -p /etc/process-compose
    ln -sf "${PROJECT_YAML}" "${TARGET_YAML}"

    # YAML構文チェック（簡易）
    if grep -q "^version:" "${PROJECT_YAML}" && grep -q "^processes:" "${PROJECT_YAML}"; then
        echo "  ✅ project.yaml appears valid"
    else
        echo ""
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "⚠️   WARNING: PROCESS-COMPOSE FALLBACK MODE"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo ""
        echo "workloads/process-compose/project.yaml validation failed."
        echo "Using seed config (minimal setup)."
        echo ""
        echo "To fix and reload:"
        echo "  1. Fix: workloads/process-compose/project.yaml"
        echo "  2. Restart: s6-svc -t /run/service/process-compose"
        echo ""
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo ""

        ln -sf "${SEED_YAML}" "${TARGET_YAML}"
    fi
else
    echo "  ⚠️  workloads/process-compose/project.yaml not found"
    echo "  Using seed config (minimal setup)"

    mkdir -p /etc/process-compose
    ln -sf "${SEED_YAML}" "${TARGET_YAML}"
fi

echo "  Using config: ${TARGET_YAML}"

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Phase 3.1: Nginx設定ファイルとHTMLのシンボリックリンク作成
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

echo ""
echo "🔍 Phase 3.1: Setting up Nginx configurations..."

UNAME=${UNAME:-$(whoami)}
MDC_REPO_ROOT=${MDC_REPO_ROOT}

# Main nginx.conf
NGINX_CONF_SOURCE="/home/${UNAME}/${MDC_REPO_ROOT}/workloads/nginx/nginx.conf"
NGINX_CONF_TARGET="/etc/nginx/nginx.conf"

if [ -f "${NGINX_CONF_SOURCE}" ]; then
  echo "  ✅ Found: ${NGINX_CONF_SOURCE}"
  ln -sf "${NGINX_CONF_SOURCE}" "${NGINX_CONF_TARGET}"
  echo "  🔗 Symlink created: ${NGINX_CONF_TARGET}"
else
  echo "  ⚠️  ${NGINX_CONF_SOURCE} not found"
  echo "  Using system default nginx.conf"
fi

# WebSocket upgrade map
WEBSOCKET_MAP_SOURCE="/home/${UNAME}/${MDC_REPO_ROOT}/workloads/nginx/conf.d/websocket-upgrade-map.conf"
WEBSOCKET_MAP_TARGET="/etc/nginx/conf.d/websocket-upgrade-map.conf"

if [ -f "${WEBSOCKET_MAP_SOURCE}" ]; then
  echo "  ✅ Found: ${WEBSOCKET_MAP_SOURCE}"
  ln -sf "${WEBSOCKET_MAP_SOURCE}" "${WEBSOCKET_MAP_TARGET}"
  echo "  🔗 Symlink created: ${WEBSOCKET_MAP_TARGET}"
else
  echo "  ⚠️  ${WEBSOCKET_MAP_SOURCE} not found"
  echo "  nginx WebSocket proxy may not work correctly"
fi

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Phase 3.1.1: Process Compose Dashboard の Nginx設定とHTMLのシンボリックリンク作成
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━


# Process Compose Dashboard - Nginx site config
DASHBOARD_CONF_SOURCE="/home/${UNAME}/${MDC_REPO_ROOT}/workloads/process-compose-dashboard/nginx/process-compose-dashboard.conf"
DASHBOARD_CONF_TARGET="/etc/nginx/sites-enabled/process-compose-dashboard.conf"

if [ -f "${DASHBOARD_CONF_SOURCE}" ]; then
  echo "  ✅ Found: ${DASHBOARD_CONF_SOURCE}"
  ln -sf "${DASHBOARD_CONF_SOURCE}" "${DASHBOARD_CONF_TARGET}"
  echo "  🔗 Symlink created: ${DASHBOARD_CONF_TARGET}"
else
  echo "  ⚠️  ${DASHBOARD_CONF_SOURCE} not found"
  echo "  Process Compose Dashboard will not be available"
fi

# Process Compose Dashboard - HTML files
DASHBOARD_HTML_SOURCE="/home/${UNAME}/${MDC_REPO_ROOT}/workloads/process-compose-dashboard/html"
DASHBOARD_HTML_TARGET="/var/www/process-compose-dashboard"

if [ -d "${DASHBOARD_HTML_SOURCE}" ]; then
  echo "  ✅ Found: ${DASHBOARD_HTML_SOURCE}"
  
  # ターゲットディレクトリが存在する場合は削除
  if [ -e "${DASHBOARD_HTML_TARGET}" ] && [ ! -L "${DASHBOARD_HTML_TARGET}" ]; then
    rm -rf "${DASHBOARD_HTML_TARGET}"
  fi
  
  ln -sfn "${DASHBOARD_HTML_SOURCE}" "${DASHBOARD_HTML_TARGET}"
  echo "  🔗 Symlink created: ${DASHBOARD_HTML_TARGET}"
else
  echo "  ⚠️  ${DASHBOARD_HTML_SOURCE} not found"
  echo "  Dashboard HTML files will not be available"
fi


# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Phase 3.1.1.1: ccxray Dashboard の Nginx設定のシンボリックリンク作成
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

CCXRAY_CONF_SOURCE="/home/${UNAME}/${MDC_REPO_ROOT}/workloads/ccxray/nginx/ccxray-dashboard.conf"
CCXRAY_CONF_TARGET="/etc/nginx/sites-enabled/ccxray-dashboard.conf"

if [ -f "${CCXRAY_CONF_SOURCE}" ]; then
  echo "  ✅ Found: ${CCXRAY_CONF_SOURCE}"
  ln -sf "${CCXRAY_CONF_SOURCE}" "${CCXRAY_CONF_TARGET}"
  echo "  🔗 Symlink created: ${CCXRAY_CONF_TARGET}"
else
  echo "  ⚠️  ${CCXRAY_CONF_SOURCE} not found"
  echo "  ccxray Dashboard will not be available"
fi

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Phase 3.1.2: Static File Server の Nginx設定と/workspace へのシンボリックリンク作成
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

# Static File Server - Nginx site config
STATIC_FILE_SERVER_CONF_SOURCE="/home/${UNAME}/${MDC_REPO_ROOT}/workloads/static-file-server/nginx/static-file-server.conf"
STATIC_FILE_SERVER_CONF_TARGET="/etc/nginx/sites-enabled/static-file-server.conf"

if [ -f "${STATIC_FILE_SERVER_CONF_SOURCE}" ]; then
  echo "  ✅ Found: ${STATIC_FILE_SERVER_CONF_SOURCE}"
  ln -sf "${STATIC_FILE_SERVER_CONF_SOURCE}" "${STATIC_FILE_SERVER_CONF_TARGET}"
  echo "  🔗 Symlink created: ${STATIC_FILE_SERVER_CONF_TARGET}"
else
  echo "  ⚠️  ${STATIC_FILE_SERVER_CONF_SOURCE} not found"
  echo "  Static File Server will not be available"
fi

# TODO: ここでいいの？問題
#   【事象】/workspace という他の用途でも使いそうなパスをここで定義している
#   【問題①】本来は static-file-server の conf 内で解決すべき内容。動的 template にするなど
#   【問題②】/workspace と同じ解決策を他の用途で取りたくなった時、二重三重と同じような symlink ができる

# Static File Server - Workspace symlink
WORKSPACE_SOURCE="/home/${UNAME}/${MDC_REPO_ROOT}"
WORKSPACE_TARGET="/workspace"

if [ -d "${WORKSPACE_SOURCE}" ]; then
  echo "  ✅ Found: ${WORKSPACE_SOURCE}"

  # ターゲットディレクトリが存在する場合は削除
  if [ -e "${WORKSPACE_TARGET}" ] && [ ! -L "${WORKSPACE_TARGET}" ]; then
    rm -rf "${WORKSPACE_TARGET}"
  fi

  ln -sfn "${WORKSPACE_SOURCE}" "${WORKSPACE_TARGET}"
  echo "  🔗 Symlink created: ${WORKSPACE_TARGET}"
else
  echo "  ⚠️  ${WORKSPACE_SOURCE} not found"
  echo "  Static File Server root directory will not be available"
fi

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "✅ Container initialization complete"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "✅ docker-entrypoint.sh finished."
echo "   s6-overlay will now start supervisord and process-compose as longrun services."
echo ""
