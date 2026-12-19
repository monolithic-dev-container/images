#!/usr/bin/env bash

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# グループ作成・衝突対応スクリプト
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# ホストOS（macOS）のユーザーグループ GID をコンテナに反映する必要がある。
# バインドマウントしたファイルのアクセス権はカーネルレベルで GID「番号」で判定されるため、
# ホスト側の GID とコンテナ側の GID を一致させる必要がある。
#
# ただし、Debian の既存グループや apt パッケージが作成するシステムグループと
# ホスト由来の GID が衝突する可能性がある。
# 例：ホスト GID 20（staff）vs Debian 内で既に使用されている GID 20（dialout）
#
# さらに、既存グループ名が異なるGIDで存在する場合も考慮する必要がある。
# 例：Debian に staff:x:50: が存在しており、ホストの GID 20 で新しい staff を作成したい
#
# この競合を回避するため、以下の 2 ステップで対応：
#
# ステップ 1: グループ名が異なるGIDで存在する場合はリネーム
#   - 既存グループ名（例：staff）が異なるGID（例：50）で存在
#   - → 既存グループを ${GROUP_NAME}-orig にリネーム
#   - 理由：グループ「名前」の重複は Linux で許可されないため
#
# ステップ 2: ホストGIDでグループを作成（衝突時は既存グループを空きGIDへ退避）
#   - GID が既に別グループで使用されている場合（root/GID 0 を除く）：
#     - 既存グループの名前は維持したまま、空き GID（60000〜）へ退避（groupmod -g）
#     - ルート FS 上で旧 GID 所有のファイルを既存グループ名へ chgrp して整合性を維持
#     - 空いたホスト GID で新しいグループを作成（権限混線・dpkg statoverride 破壊を防止）
#   - GID 0 (root) のみ退避不可のため -o で重複作成
#   - GID が存在しない → 新規作成
#   - グループが既に正しく設定されている → 何もしない
#
# 複数回実行時の冪等性
# - グループが既に正しく設定されている場合は何もしない
# - これにより、複数回 docker build しても同じ結果が得られる
#
# 使用方法：
#   setup-group.sh <group_name> <group_gid>
#
# 例：
#   setup-group.sh staff 20
#   setup-group.sh docker 0
#
# 補足：UID はホスト由来でも 1000 以上、apt パッケージのシステム UID は 100 台以下のため衝突しない。
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

set -euo pipefail

GROUP_NAME="${1:-}"
GROUP_GID="${2:-}"

if [ -z "${GROUP_NAME}" ] || [ -z "${GROUP_GID}" ]; then
  echo "Usage: $0 <group_name> <group_gid>" >&2
  exit 1
fi

if ! [[ "${GROUP_GID}" =~ ^[0-9]+$ ]]; then
  echo "Invalid GID: ${GROUP_GID} (must be a non-negative integer)" >&2
  exit 1
fi

echo "Setting up group: ${GROUP_NAME} (GID: ${GROUP_GID})"

# 空き GID（60000〜）を探索する
find_free_gid() {
  local candidate=60000
  while awk -F: -v gid="${candidate}" '$3 == gid { found=1 } END { exit !found }' /etc/group; do
    candidate=$((candidate + 1))
  done
  echo "${candidate}"
}

# 冪等性チェック: すでに目的の名前・GID で構成済みなら何もしない
EXISTING_GID=$(getent group "${GROUP_NAME}" 2>/dev/null | cut -d: -f3 || echo "")
if [ -n "${EXISTING_GID}" ] && [ "${EXISTING_GID}" = "${GROUP_GID}" ]; then
  echo "  Group '${GROUP_NAME}' already configured correctly"
  exit 0
fi

# ステップ 1: 同名グループが異なる GID で存在する場合はリネームして名前を空ける
if [ -n "${EXISTING_GID}" ] && [ "${EXISTING_GID}" != "${GROUP_GID}" ]; then
  RENAME_TARGET="${GROUP_NAME}-orig"
  suffix=2
  while getent group "${RENAME_TARGET}" >/dev/null 2>&1; do
    RENAME_TARGET="${GROUP_NAME}-orig-${suffix}"
    suffix=$((suffix + 1))
  done
  echo "  Renaming existing group '${GROUP_NAME}' (GID ${EXISTING_GID}) to '${RENAME_TARGET}'"
  groupmod -n "${RENAME_TARGET}" "${GROUP_NAME}"
fi

# ステップ 2: ホスト GID でグループを作成（衝突する非 root 既存グループは空き GID へ退避）
EXISTING_GROUP=$(awk -F: -v gid="${GROUP_GID}" '$3 == gid { print $1; exit }' /etc/group || echo "")
if [ -n "${EXISTING_GROUP}" ] && [ "${EXISTING_GROUP}" != "${GROUP_NAME}" ]; then
  # GID 0 (root) はカーネル上退避不可のため -o で重複 GID を許可して作成する
  if [ "${GROUP_GID}" = "0" ] || [ "${EXISTING_GROUP}" = "root" ]; then
    echo "  GID ${GROUP_GID} is protected group '${EXISTING_GROUP}'"
    if ! getent group "${GROUP_NAME}" >/dev/null 2>&1; then
      echo "  Creating '${GROUP_NAME}' with GID ${GROUP_GID} (duplicate GID allowed)"
      groupadd -o -g "${GROUP_GID}" "${GROUP_NAME}"
    else
      echo "  Group '${GROUP_NAME}' already exists"
    fi
  else
    FREE_GID=$(find_free_gid)
    echo "  Relocating existing group '${EXISTING_GROUP}' from GID ${GROUP_GID} to ${FREE_GID} (preserving group name)"
    groupmod -g "${FREE_GID}" "${EXISTING_GROUP}"
    find / -xdev \( -path /proc -o -path /sys -o -path /dev \) -prune -o \
      -gid "${GROUP_GID}" -exec chgrp -h "${EXISTING_GROUP}" {} +
    echo "  Creating '${GROUP_NAME}' with GID ${GROUP_GID}"
    groupadd -g "${GROUP_GID}" "${GROUP_NAME}"
  fi
elif ! getent group "${GROUP_NAME}" >/dev/null 2>&1; then
  echo "  Creating '${GROUP_NAME}' with GID ${GROUP_GID}"
  groupadd -g "${GROUP_GID}" "${GROUP_NAME}"
else
  echo "  Group '${GROUP_NAME}' already configured correctly"
fi
