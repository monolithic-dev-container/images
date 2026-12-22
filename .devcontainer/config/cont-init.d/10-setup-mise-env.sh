#!/command/with-contenv bash
set -euo pipefail

echo "Setting up mise environment for s6 services..."

export HOME=/home/${UNAME}

# この oneshot は supervisord と process-compose の依存先である。ここが
# S6_CMD_WAIT_FOR_SERVICES_MAXTIME（Dockerfile で 60 秒）を超えると s6-rc ごと
# 打ち切られ、supervisord 配下の全 program が起動しない。各 mise コマンドに
# timeout を掛け、上限の手前で理由を出して終わらせる。
MISE_TRUST_TIMEOUT_SEC=15
MISE_ENV_TIMEOUT_SEC=30

# mise 設定ファイルを trust する（対話的な確認を回避）
#
# 対象はリポジトリの .mise.toml 1 本に限る。--all は mise 2026.9 系で
# 「親と子ディレクトリすべて」を走査する仕様になっており、$HOME から実行すると
# bind mount したリポジトリ群と worktree を全部辿って 60 秒の上限を超える。
# 2026-10-02 の rebuild では、これで supervisord が起動しなかった。
MISE_CONFIG_PATH="/home/${UNAME}/${MDC_REPO_ROOT}/.mise.toml"
echo "  Trusting ${MISE_CONFIG_PATH}..."
if ! timeout "${MISE_TRUST_TIMEOUT_SEC}" su - "${UNAME}" -c "mise trust '${MISE_CONFIG_PATH}'" >/dev/null 2>&1; then
    # trust できなくても mise env は動くことがあるため、ここでは止めない
    echo "  ⚠️  mise trust が失敗しました（上限 ${MISE_TRUST_TIMEOUT_SEC} 秒。続行します）" >&2
fi

# mise env の出力を解析して、各環境変数を s6 の環境変数ディレクトリに書き込む
#
# su - はログインシェルなので ~/env.sh などの echo も標準出力へ混ざる。
# 環境変数として取り込むのは `export KEY=VALUE` の行だけにする。
if ! MISE_ENV_OUTPUT="$(timeout "${MISE_ENV_TIMEOUT_SEC}" su - "${UNAME}" -c 'mise env -s bash')"; then
    echo "❌ mise env -s bash が失敗しました（上限 ${MISE_ENV_TIMEOUT_SEC} 秒）" >&2
    echo "   supervisord と process-compose は起動しません。コンテナ内で次を実行して原因を確認してください:" >&2
    echo "   time mise env -s bash" >&2
    exit 1
fi

while IFS= read -r line; do
    case "$line" in
        export\ *=*) ;;
        *) continue ;;
    esac
    line="${line#export }"
    key="${line%%=*}"
    value="${line#*=}"

    # 値のクォートを除去
    value=$(echo "$value" | sed "s/^['\"]//;s/['\"]$//")

    # s6 環境変数に書き込む。with-contenv（s6-envdir）はどのサービスの起動でもこの
    # ディレクトリを全部読むので、書き換え途中の空のファイルを読ませないよう、隠しファイル
    # （s6-envdir も docker-entrypoint も読まない）に書いてから置き換える。
    printf "%s" "$value" > "/run/s6/container_environment/.$key.tmp"
    mv -f "/run/s6/container_environment/.$key.tmp" "/run/s6/container_environment/$key"
    echo "  Set $key"
done <<< "${MISE_ENV_OUTPUT}"

echo "mise environment setup complete"
