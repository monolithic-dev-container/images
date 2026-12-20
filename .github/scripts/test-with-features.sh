#!/usr/bin/env bash
# Builds the finished image from a locally built base and the Features of
# monolithic-dev-container/features (checked out at the commit in
# .github/features-ref), as a repository using the base would with
# devcontainer build, then starts it as Docker Compose does and checks that each
# part that moved out of the base works from its Feature:
#   code-server, sshd, docker-socket, encrypted-dirs, host-repos
#
# Usage: test-with-features.sh <base image> <features checkout>
set -uo pipefail

BASE="${1:?usage: test-with-features.sh <base image> <features checkout>}"
FEATURES="${2:?usage: test-with-features.sh <base image> <features checkout>}"
WORK="$(mktemp -d)"
IMG=mdc-with-features:test
pass=0
fail=0
rows=()

ok() { echo "PASS: $*"; pass=$((pass + 1)); rows+=("| PASS | $* |"); }
ng() { echo "FAIL: $*"; fail=$((fail + 1)); rows+=("| FAIL | $* |"); }
expect() { if [ "$2" = "$3" ]; then ok "$1 = $2"; else ng "$1: got '$2', want '$3'"; fi; }

cleanup() {
  docker rm -f mdc-f >/dev/null 2>&1 || true
  rm -rf "${WORK}" 2>/dev/null || sudo rm -rf "${WORK}"
}
trap cleanup EXIT

# 1. The finished image: base + all five Features, from local Feature folders.
cfg="${WORK}/image/.devcontainer"
mkdir -p "${cfg}/features"
for f in code-server sshd docker-socket encrypted-dirs host-repos; do
  cp -R "${FEATURES}/src/${f}" "${cfg}/features/${f}"
done
cat > "${cfg}/devcontainer.json" <<JSON
{
  "image": "${BASE}",
  "features": {
    "./features/code-server": {},
    "./features/sshd": {},
    "./features/docker-socket": {},
    "./features/encrypted-dirs": {},
    "./features/host-repos": {}
  }
}
JSON
if ! devcontainer build --workspace-folder "${WORK}/image" --image-name "${IMG}" > "${WORK}/build.log" 2>&1; then
  tail -n 80 "${WORK}/build.log"
  echo "RESULT: the finished image did not build"
  exit 1
fi
ok "devcontainer build with the five Features"

# 2. Start it as Docker Compose does: the workspace, the host's Docker socket,
#    FUSE, and a mounts file for host-repos.
ws="${WORK}/ws"
mkdir -p "${ws}/.devcontainer/tmp" /tmp/mdc-shared-root
cat > "${ws}/.devcontainer/tmp/repos-mounts.json" <<'JSON'
{ "masked": [], "roots": [ { "path": "/srv/shared-root", "home_link": "/home/mdc/shared-root" } ] }
JSON
chmod -R a+rX "${ws}"
docker run -d --name mdc-f -e UNAME=mdc -e GNAME=mdc -e MDC_REPO_ROOT=ws \
  -v "${ws}:/home/mdc/ws" \
  -v /tmp/mdc-shared-root:/srv/shared-root \
  -v /var/run/docker.sock:/var/run/docker-host.sock \
  --device /dev/fuse --cap-add SYS_ADMIN --security-opt apparmor:unconfined \
  -p 127.0.0.1:4035:4035 \
  "${IMG}" >/dev/null

sv() { docker exec mdc-f supervisorctl -c /etc/supervisor/supervisord.conf "$@" 2>/dev/null; }
state_of() {
  local st=""
  for _ in $(seq 1 90); do
    st="$(sv status "$1" | awk '{print $2}')"
    [ "${st}" = RUNNING ] && break
    sleep 2
  done
  echo "${st}"
}

expect "code-server (Feature)" "$(state_of code-server)" RUNNING
expect "sshd (Feature)" "$(state_of sshd)" RUNNING
expect "crypt-mount-reaper (Feature)" "$(state_of crypt-mount-reaper)" RUNNING

code=""
for _ in $(seq 1 30); do
  code="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:4035/healthz)"
  [ "${code}" = 200 ] && break
  sleep 2
done
expect "code-server /healthz from the host" "${code}" 200

# docker-socket: the relay serves the runner's own daemon inside the container.
expect "docker CLI through the relay, as mdc" "$(docker exec -u mdc mdc-f docker version --format '{{.Server.Version}}' 2>/dev/null | grep -c .)" 1
expect "relayed socket owner" "$(docker exec mdc-f stat -c %U:%G /var/run/docker.sock 2>/dev/null)" root:docker

# sshd: key login as mdc on the default port.
docker exec -u mdc mdc-f bash -c 'mkdir -p ~/.ssh && ssh-keygen -q -t ed25519 -N "" -f ~/.ssh/t && cp ~/.ssh/t.pub ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys'
expect "ssh key login as mdc" "$(docker exec -u mdc mdc-f ssh -p 2222 -i /home/mdc/.ssh/t -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR mdc@127.0.0.1 id -un 2>&1)" mdc

# encrypted-dirs: the s6 services are up (automount runs only when the kernel has autofs).
expect "autofs-daemon s6 service is up" "$(docker exec mdc-f /command/s6-svstat -o up /run/service/autofs-daemon 2>/dev/null)" true
expect "crypt-mount on PATH" "$(docker exec mdc-f sh -c 'command -v crypt-mount')" /usr/local/bin/crypt-mount

# host-repos: the oneshot ran after docker-entrypoint and made the alias.
alias_target=""
for _ in $(seq 1 30); do
  alias_target="$(docker exec mdc-f readlink /home/mdc/shared-root 2>/dev/null)"
  [ -n "${alias_target}" ] && break
  sleep 1
done
expect "host-repos alias" "${alias_target}" /srv/shared-root

if [ "${fail}" -ne 0 ]; then
  echo "---- container log ----"
  docker logs mdc-f 2>&1 | tail -n 80
fi

{
  echo "### With the Features ($(uname -m))"
  echo ""
  echo "| Result | Check |"
  echo "| --- | --- |"
  printf '%s\n' "${rows[@]}"
} >> "${GITHUB_STEP_SUMMARY:-/dev/null}"

echo "RESULT: pass=${pass} fail=${fail}"
[ "${fail}" -eq 0 ]
