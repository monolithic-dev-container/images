#!/usr/bin/env bash
# Clean-room check of what this repository publishes.
#
# The forbidden-word pattern is never stored in this repository. It is read
# from the FORBIDDEN_PATTERN environment variable (a repository secret in CI).
#
# Logs of a public repository are readable by anyone, so this script never
# prints the content of a matched line. It prints, per stage, the number of
# hits, PASS/FAIL, and where the hits are (commit ID or file path).
#
# Usage:
#   verify-published.sh repo <git dir>
#       Stage 1: git log --all --format=fuller (every commit of every ref)
#       Stage 2: git grep over the tree of every branch and tag
#   verify-published.sh manifest <image@sha256:...>
#       Stage 3: imagetools inspect --raw and --format '{{json .}}'
#       Also writes <arch>_digest=<digest> for linux/amd64 and linux/arm64
#       to $GITHUB_OUTPUT when it is set.
#   verify-published.sh image <image-repo@sha256:...> <os/arch>
#       Stage 4: docker history --no-trunc
#       Stage 5: docker create + docker cp of selected paths, then grep
set -euo pipefail

export LC_ALL=C.UTF-8

# Paths copied out of the image in stage 5. If any of them cannot be copied,
# or nothing is copied at all, stage 5 fails.
STAGE5_TARGETS=(
  /etc/s6-overlay
  /etc/supervisor
  /etc/process-compose
  /etc/skel
  /etc/apt/sources.list.d
  /usr/local/bin
  /sbin/mount.gocryptfs
)

fail_count=0
summary_rows=()

WORK="$(mktemp -d)"
CID=""
cleanup() {
  if [ -n "${CID}" ]; then
    docker rm -f "${CID}" >/dev/null 2>&1 || true
  fi
  rm -rf "${WORK}"
}
trap cleanup EXIT

log() {
  printf '%s\n' "$*"
}

record() {
  # record <stage> <result> <hits> <note>
  summary_rows+=("| $1 | $2 | $3 | $4 |")
  if [ "$2" = "PASS" ]; then
    log "PASS [$1]: $3 hit(s). $4"
  else
    log "FAIL [$1]: $3 hit(s). $4" >&2
    fail_count=$((fail_count + 1))
  fi
}

write_summary() {
  local title="$1"
  if [ -z "${GITHUB_STEP_SUMMARY:-}" ]; then
    return 0
  fi
  {
    printf '## %s\n\n' "${title}"
    printf '| Stage | Result | Hits | Note |\n'
    printf '| --- | --- | --- | --- |\n'
    printf '%s\n' "${summary_rows[@]}"
    printf '\n'
  } >> "${GITHUB_STEP_SUMMARY}"
}

require_pattern() {
  if [ -z "${FORBIDDEN_PATTERN:-}" ]; then
    log "ERROR: FORBIDDEN_PATTERN is empty. Register the repository secret first." >&2
    exit 2
  fi
  # grep exits with 2 when the regular expression is invalid.
  local rc=0
  printf '' | grep -E -i -e "${FORBIDDEN_PATTERN}" >/dev/null 2>&1 || rc=$?
  if [ "${rc}" -eq 2 ]; then
    log "ERROR: FORBIDDEN_PATTERN is not a valid extended regular expression." >&2
    exit 2
  fi
}

# Prints the number of matching lines in a file (0 when none).
# grep exits 0 on a match, 1 on no match and 2 on an error. An error must not
# turn into "0 hits", so it stops the script.
count_hits() {
  local n rc=0
  n="$(grep -c -I -E -i -e "${FORBIDDEN_PATTERN}" "$1" 2>/dev/null)" || rc=$?
  if [ "${rc}" -gt 1 ]; then
    log "ERROR: grep failed on $1" >&2
    exit 2
  fi
  printf '%s' "${n:-0}"
}

# Prints a comma separated list of the given lines, at most 20 of them.
join_list() {
  local items=("$@")
  local out=""
  local i
  for i in "${!items[@]}"; do
    if [ "${i}" -ge 20 ]; then
      out="${out}, ... ($(( ${#items[@]} - 20 )) more)"
      break
    fi
    if [ -z "${out}" ]; then
      out="\`${items[$i]}\`"
    else
      out="${out}, \`${items[$i]}\`"
    fi
  done
  printf '%s' "${out}"
}

cmd_repo() {
  local repo_dir="$1"
  local work="${WORK}"

  if ! git -C "${repo_dir}" rev-parse --git-dir >/dev/null 2>&1; then
    log "ERROR: ${repo_dir} is not a git repository" >&2
    exit 2
  fi
  if [ "$(git -C "${repo_dir}" rev-parse --is-shallow-repository)" = "true" ]; then
    log "ERROR: shallow clone. Check out with fetch-depth: 0." >&2
    exit 2
  fi

  # Stage 1: author / committer / dates / message of every commit of every ref.
  local commits=() hit_commits=() total=0 c n
  mapfile -t commits < <(git -C "${repo_dir}" rev-list --all)
  for c in "${commits[@]}"; do
    git -C "${repo_dir}" show -s --format=fuller "${c}" > "${work}/commit.txt"
    n="$(count_hits "${work}/commit.txt")"
    if [ "${n}" -gt 0 ]; then
      total=$((total + n))
      hit_commits+=("${c}")
    fi
  done
  if [ "${#commits[@]}" -eq 0 ]; then
    record "1: git log --all --format=fuller" "FAIL" "-" "no commits found"
  elif [ "${total}" -eq 0 ]; then
    record "1: git log --all --format=fuller" "PASS" 0 "${#commits[@]} commits"
  else
    record "1: git log --all --format=fuller" "FAIL" "${total}" "commits: $(join_list "${hit_commits[@]}")"
  fi

  # Stage 2: every file of every branch and tag.
  local refs=() hit_paths=()
  mapfile -t refs < <(git -C "${repo_dir}" for-each-ref --format='%(refname)' refs/remotes refs/tags \
    | grep -v -E '/HEAD$' || true)
  if [ "${#refs[@]}" -eq 0 ]; then
    refs=(HEAD)
  fi
  total=0
  # git grep prints "<ref>:<path>:<count>" for each tree when given -c.
  local rc=0
  git -C "${repo_dir}" grep -c -I -i -E -e "${FORBIDDEN_PATTERN}" "${refs[@]}" > "${work}/grep.txt" 2>/dev/null || rc=$?
  if [ "${rc}" -gt 1 ]; then
    log "ERROR: git grep failed (exit ${rc})" >&2
    exit 2
  fi
  while IFS= read -r line; do
    [ -n "${line}" ] || continue
    n="${line##*:}"
    total=$((total + n))
    hit_paths+=("${line%:*}")
  done < "${work}/grep.txt"
  if [ "${total}" -eq 0 ]; then
    record "2: git grep (all branches and tags)" "PASS" 0 "${#refs[@]} refs"
  else
    record "2: git grep (all branches and tags)" "FAIL" "${total}" "files: $(join_list "${hit_paths[@]}")"
  fi

  write_summary "Repository (stages 1-2)"
}

cmd_manifest() {
  local image_ref="$1"
  local work="${WORK}"

  # Stage 3: manifest list, per-platform manifests and OCI labels.
  if ! docker buildx imagetools inspect --raw "${image_ref}" > "${work}/index.json" 2>/dev/null; then
    record "3: imagetools inspect --raw" "FAIL" "-" "could not read the manifest without credentials"
    write_summary "Manifest (stage 3)"
    exit 1
  fi
  cp "${work}/index.json" "${work}/stage3.txt"
  local scope="index, manifests and image configs"
  if ! docker buildx imagetools inspect --format '{{json .}}' "${image_ref}" >> "${work}/stage3.txt" 2>/dev/null; then
    record "3: imagetools inspect --format json" "FAIL" "-" "could not read the image config without credentials"
    scope="index only"
  fi
  local n
  n="$(count_hits "${work}/stage3.txt")"
  if [ "${n}" -eq 0 ]; then
    record "3: grep manifest and labels" "PASS" 0 "${scope}, read without credentials"
  else
    record "3: grep manifest and labels" "FAIL" "${n}" "match in ${scope}"
  fi

  # Resolve the per-platform manifest digests for stages 4-5 from the index.
  local plat os arch digest
  for plat in linux/amd64 linux/arm64; do
    os="${plat%/*}"
    arch="${plat#*/}"
    digest="$(jq -r --arg os "${os}" --arg arch "${arch}" \
      '[.manifests[]? | select(.platform.os == $os and .platform.architecture == $arch) | .digest] | if length == 1 then .[0] else "" end' \
      "${work}/index.json")"
    if [[ ! "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
      record "3: platform ${plat}" "FAIL" "-" "no single manifest for ${plat} in the index"
      continue
    fi
    log "INFO [${plat}]: ${digest}"
    if [ -n "${GITHUB_OUTPUT:-}" ]; then
      printf '%s_digest=%s\n' "${arch}" "${digest}" >> "${GITHUB_OUTPUT}"
    fi
  done

  write_summary "Manifest (stage 3)"
}

cmd_image() {
  local plat_ref="$1"
  local plat="$2"
  local work="${WORK}"

  local title="Image ${plat} (stages 4-5)"

  # Pull without credentials, by the platform's own manifest digest, so that
  # the layers of exactly this architecture are checked.
  if ! docker pull --quiet --platform "${plat}" "${plat_ref}" >/dev/null 2>"${work}/pull-err.txt"; then
    record "4-5: pull ${plat}" "FAIL" "-" "could not pull without credentials"
    write_summary "${title}"
    exit 1
  fi
  local actual
  actual="$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "${plat_ref}")"
  if [ "${actual}" != "${plat}" ]; then
    record "4-5: pull ${plat}" "FAIL" "-" "pulled image is ${actual}"
    write_summary "${title}"
    exit 1
  fi
  record "pull ${plat}" "PASS" 0 "pulled without credentials"

  # Stage 4: the command that created each layer.
  docker history --no-trunc "${plat_ref}" > "${work}/history.txt"
  local n
  n="$(count_hits "${work}/history.txt")"
  if [ "${n}" -eq 0 ]; then
    record "4: docker history --no-trunc (${plat})" "PASS" 0 "$(wc -l < "${work}/history.txt" | tr -d ' ') lines"
  else
    record "4: docker history --no-trunc (${plat})" "FAIL" "${n}" "match in layer history"
  fi

  # Stage 5: text files inside the image.
  local fsdir="${work}/fs"
  mkdir -p "${fsdir}"
  CID="$(docker create --platform "${plat}" "${plat_ref}")"
  local missing=() target
  for target in "${STAGE5_TARGETS[@]}"; do
    mkdir -p "${fsdir}$(dirname "${target}")"
    if ! docker cp "${CID}:${target}" "${fsdir}$(dirname "${target}")/" 2>/dev/null; then
      missing+=("${target}")
    fi
  done
  docker rm -f "${CID}" >/dev/null 2>&1 || true
  CID=""

  local file_count
  file_count="$(find "${fsdir}" -type f | wc -l | tr -d ' ')"
  if [ "${#missing[@]}" -gt 0 ]; then
    record "5: files in image (${plat})" "FAIL" "-" "could not copy: $(join_list "${missing[@]}")"
  elif [ "${file_count}" -eq 0 ]; then
    record "5: files in image (${plat})" "FAIL" "-" "copied 0 files"
  else
    local hit_paths=() total=0 line rc=0
    # grep -c prints "<path>:<count>" for every file; keep only non-zero ones.
    (cd "${fsdir}" && grep -r -c -I -i -E -e "${FORBIDDEN_PATTERN}" .) > "${work}/fs-grep.txt" 2>/dev/null || rc=$?
    while IFS= read -r line; do
      n="${line##*:}"
      [ "${n}" -gt 0 ] || continue
      total=$((total + n))
      line="${line%:*}"
      hit_paths+=("${line#.}")
    done < "${work}/fs-grep.txt"
    if [ "${rc}" -gt 1 ]; then
      record "5: files in image (${plat})" "FAIL" "-" "some copied files could not be read"
    elif [ "${total}" -eq 0 ]; then
      record "5: files in image (${plat})" "PASS" 0 "${file_count} files"
    else
      record "5: files in image (${plat})" "FAIL" "${total}" "files: $(join_list "${hit_paths[@]}")"
    fi
  fi

  write_summary "${title}"
}

main() {
  local sub="${1:-}"
  case "${sub}" in
    repo)
      [ $# -eq 2 ] || { log "Usage: $0 repo <git dir>" >&2; exit 2; }
      require_pattern
      cmd_repo "$2"
      ;;
    manifest)
      [ $# -eq 2 ] || { log "Usage: $0 manifest <image@sha256:...>" >&2; exit 2; }
      require_pattern
      cmd_manifest "$2"
      ;;
    image)
      [ $# -eq 3 ] || { log "Usage: $0 image <image@sha256:...> <os/arch>" >&2; exit 2; }
      require_pattern
      cmd_image "$2" "$3"
      ;;
    *)
      log "Usage: $0 {repo|manifest|image} ..." >&2
      exit 2
      ;;
  esac

  if [ "${fail_count}" -ne 0 ]; then
    log "FAILED: ${fail_count} check(s) failed." >&2
    exit 1
  fi
  log "ALL PASSED"
}

main "$@"
