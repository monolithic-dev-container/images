#!/usr/bin/env bash
# Starts a locally built base image with plain docker run (as docker compose
# does, with UNAME, MDC_REPO_ROOT and the workspace bind-mounted) and checks
# how supervisord and process-compose choose their configuration:
#   - layered: Feature snippets, then the user's snippets
#   - safe mode: a broken user snippet is left out
#   - legacy: workloads/supervisord/project.conf is used as the single file
#
# Usage: test-base.sh <image>
set -uo pipefail

IMG="${1:?usage: test-base.sh <image>}"
WORK="$(mktemp -d)"
pass=0
fail=0
rows=()

ok() { echo "PASS: $*"; pass=$((pass + 1)); rows+=("| PASS | $* |"); }
ng() { echo "FAIL: $*"; fail=$((fail + 1)); rows+=("| FAIL | $* |"); }
expect() { if [ "$2" = "$3" ]; then ok "$1 = $2"; else ng "$1: got '$2', want '$3'"; fi; }

cleanup() {
  docker rm -f mdc-t >/dev/null 2>&1 || true
  rm -rf "${WORK}" 2>/dev/null || sudo rm -rf "${WORK}"
}
trap cleanup EXIT

sv() { docker exec mdc-t supervisorctl -c /etc/supervisor/supervisord.conf "$@" 2>/dev/null; }

# Waits until supervisord answers (exit 4 = cannot connect, 2 = no config yet).
wait_up() {
  local i rc
  for i in $(seq 1 180); do
    sv status >/dev/null
    rc=$?
    if [ "${rc}" -ne 4 ] && [ "${rc}" -ne 2 ]; then
      echo "supervisord answered after ${i}s"
      return 0
    fi
    sleep 1
  done
  echo "supervisord did not answer within 180s; container log:"
  docker logs mdc-t 2>&1 | tail -n 60
  return 1
}

# Prints the program's state once it has left STARTING (up to 30 s).
state_of() {
  local i st=""
  for i in $(seq 1 30); do
    st="$(sv status "$1" | awk '{print $2}')"
    [ "${st}" != "STARTING" ] && [ -n "${st}" ] && break
    sleep 1
  done
  echo "${st}"
}

pc_processes() {
  local port
  port="$(docker exec mdc-t printenv PROCESS_COMPOSE_PORT)"
  docker exec -u mdc mdc-t process-compose process list -p "${port}" 2>/dev/null | awk '{print $1}' | sort | tr '\n' ' '
}

run() { # run <workspace dir>
  docker rm -f mdc-t >/dev/null 2>&1 || true
  docker run -d --name mdc-t -e UNAME=mdc -e GNAME=mdc -e MDC_REPO_ROOT=ws \
    -v "$1:/home/mdc/ws" "${IMG}" >/dev/null
  wait_up
}

# ---------------------------------------------------------------------------
# 1. Layered: Feature snippets, then the user's snippets
# ---------------------------------------------------------------------------
ws="${WORK}/layered"
mkdir -p "${ws}/workloads/supervisord/conf.d" "${ws}/workloads/process-compose"
printf '[program:mine]\ncommand=sleep 200000\nuser=%%(ENV_UNAME)s\n' > "${ws}/workloads/supervisord/conf.d/mine.conf"
printf 'version: "0.5"\nprocesses:\n  mineproc:\n    command: "sleep 200000"\n' > "${ws}/workloads/process-compose/mine.yaml"
chmod -R a+rX "${ws}"
if run "${ws}"; then
  expect "contract" "$(docker exec mdc-t cat /etc/mdc/contract)" "1"
  # Parts that moved to Features are not in the image (v0.2.0).
  expect "commands that moved to Features" "$(docker exec mdc-t sh -c 'for c in code-server docker gocryptfs age automount socat; do command -v "$c"; done' | tr '\n' ' ')" ""
  expect "s6 services that moved to Features" "$(docker exec mdc-t sh -c 'ls -d /etc/s6-overlay/s6-rc.d/docker-sock-proxy /etc/s6-overlay/s6-rc.d/autofs-setup /etc/s6-overlay/s6-rc.d/autofs-daemon /sbin/mount.gocryptfs 2>/dev/null' | tr '\n' ' ')" ""
  expect "seed.conf loads (fallback with only safe.d)" "$(docker exec mdc-t env UNAME=mdc MDC_REPO_ROOT=ws /usr/bin/python3 -W ignore -c 'from supervisor.options import ServerOptions; o = ServerOptions(); o.realize(args=["-c", "/etc/supervisor/seed.conf"]); print("ok")' 2>&1)" "ok"
  expect "supervisord config" "$(docker exec mdc-t readlink /etc/supervisor/supervisord.conf)" "/etc/supervisor/mdc-layered.conf"
  expect "user's supervisord program" "$(state_of mine)" "RUNNING"
  case "$(pc_processes)" in *mineproc*) ok "user's process-compose process listed";; *) ng "process-compose processes: '$(pc_processes)'";; esac
  # docker-entrypoint reads every file in /run/s6/container_environment, and
  # 10-setup-mise-env rewrites them (PATH included). Run side by side, the
  # entrypoint could read a PATH that was just emptied and stop at "basename:
  # No such file or directory". The mise step must start only after it.
  log_text="$(docker logs mdc-t 2>&1)"
  ep_line="$(grep -n 'service docker-entrypoint successfully started' <<< "${log_text}" | head -n 1 | cut -d: -f1)"
  mise_line="$(grep -n 'service 10-setup-mise-env: starting' <<< "${log_text}" | head -n 1 | cut -d: -f1)"
  if [ -n "${ep_line}" ] && [ -n "${mise_line}" ] && [ "${ep_line}" -lt "${mise_line}" ]; then ok "10-setup-mise-env starts after docker-entrypoint finished"; else ng "start order: docker-entrypoint done at line '${ep_line}', 10-setup-mise-env starting at line '${mise_line}'"; fi
  if docker exec mdc-t mdc-check-startup >/dev/null 2>&1; then ok "mdc-check-startup passes when everything is up"; else ng "mdc-check-startup failed on a good start: $(docker exec mdc-t mdc-check-startup 2>&1 | tail -n 3 | tr '\n' ' ')"; fi
else
  ng "did not come up (layered)"
fi

# ---------------------------------------------------------------------------
# 1b. A program that cannot start: mdc-check-startup reports it
# ---------------------------------------------------------------------------
ws="${WORK}/fatal"
mkdir -p "${ws}/workloads/supervisord/conf.d"
printf '[program:dies]\ncommand=/bin/false\nautostart=true\nstartretries=0\nstartsecs=1\n' > "${ws}/workloads/supervisord/conf.d/dies.conf"
chmod -R a+rX "${ws}"
if run "${ws}"; then
  out="$(docker exec -e MDC_STARTUP_SUPERVISOR_WAIT_SEC=30 mdc-t mdc-check-startup 2>&1)"; rc=$?
  if [ "${rc}" -ne 0 ] && grep -q 'dies (FATAL)' <<< "${out}"; then ok "mdc-check-startup fails and names the FATAL program"; else ng "mdc-check-startup with a FATAL program: rc=${rc}, output: $(tail -n 3 <<< "${out}" | tr '\n' ' ')"; fi
else
  ng "did not come up (fatal program)"
fi

# ---------------------------------------------------------------------------
# 2. Safe mode: a broken user snippet is left out
# ---------------------------------------------------------------------------
ws="${WORK}/broken"
mkdir -p "${ws}/workloads/supervisord/conf.d" "${ws}/workloads/process-compose"
printf '[program:broken]\nautostart=true\n' > "${ws}/workloads/supervisord/conf.d/broken.conf"
printf 'version: "0.5"\nprocesses:\n  bad:\n    command: x\n    depends_on:\n      nope:\n        condition: process_started\n' > "${ws}/workloads/process-compose/bad.yaml"
chmod -R a+rX "${ws}"
if run "${ws}"; then
  expect "supervisord config (safe mode)" "$(docker exec mdc-t readlink /etc/supervisor/supervisord.conf)" "/etc/supervisor/mdc-safe.conf"
  # Read the whole log into a variable before grep. With pipefail, piping
  # docker logs into grep -q fails at random: grep exits at the first match,
  # docker logs is killed by SIGPIPE and the pipeline reports no match.
  # process-compose is its own s6 service, so also wait for its line.
  found=no
  for _ in $(seq 1 30); do
    log_text="$(docker logs mdc-t 2>&1)"
    if grep -q 'mdc-process-compose-files: WARNING: SAFE MODE' <<< "${log_text}"; then found=yes; break; fi
    sleep 1
  done
  if [ "${found}" = yes ]; then ok "process-compose left the broken file out"; else ng "no process-compose safe mode in the log after 30s"; fi
else
  ng "did not come up (safe mode)"
fi

# ---------------------------------------------------------------------------
# 3. Legacy single file
# ---------------------------------------------------------------------------
ws="${WORK}/legacy"
mkdir -p "${ws}/workloads/supervisord"
cat > "${ws}/workloads/supervisord/project.conf" <<'CONF'
[unix_http_server]
file=/var/run/supervisor.sock
[supervisord]
nodaemon=true
user=root
logfile=/dev/stdout
logfile_maxbytes=0
[rpcinterface:supervisor]
supervisor.rpcinterface_factory = supervisor.rpcinterface:make_main_rpcinterface
[supervisorctl]
serverurl=unix:///var/run/supervisor.sock
[program:legacy]
command=sleep 400000
CONF
chmod -R a+rX "${ws}"
if run "${ws}"; then
  expect "legacy config" "$(docker exec mdc-t readlink /etc/supervisor/supervisord.conf)" "/home/mdc/ws/workloads/supervisord/project.conf"
  expect "legacy program" "$(state_of legacy)" "RUNNING"
else
  ng "did not come up (legacy)"
fi

{
  echo "### Checks ($(uname -m))"
  echo ""
  echo "| Result | Check |"
  echo "| --- | --- |"
  printf '%s\n' "${rows[@]}"
} >> "${GITHUB_STEP_SUMMARY:-/dev/null}"

echo "RESULT: pass=${pass} fail=${fail}"
[ "${fail}" -eq 0 ]
