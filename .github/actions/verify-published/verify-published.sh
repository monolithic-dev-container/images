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
#   verify-published.sh artifact {feature|template} <ghcr.io/...@sha256:...>
#       For a Dev Container Feature or Template (an OCI artifact whose layer
#       is a tar file, with no layer history), read from the registry API
#       without credentials:
#       Stage 3: the manifest, its annotations and the config blob
#       Stage 5: every file in every layer, file names included
#       Stage 4 does not apply: these artifacts have no layer history.
set -euo pipefail

export LC_ALL=C.UTF-8

# Largest layer that stage 5 downloads for a Feature or Template. Published
# Features and Templates are a few hundred KB; anything near this limit is not
# one and fails the check.
ARTIFACT_MAX_LAYER_BYTES=$((256 * 1024 * 1024))

# Paths copied out of the image in stage 5. If any of them cannot be copied,
# or nothing is copied at all, stage 5 fails. From base v0.2.0 on, the
# gocryptfs mount helper comes from the encrypted-dirs Feature, whose files
# are checked when that Feature is published.
STAGE5_TARGETS=(
  /etc/s6-overlay
  /etc/supervisor
  /etc/process-compose
  /etc/skel
  /etc/apt/sources.list.d
  /usr/local/bin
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
  # HEAD as well: on a pull request it is the merge commit, which no branch
  # or tag points to.
  refs+=(HEAD)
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

# ---------------------------------------------------------------------------
# Dev Container Features and Templates (OCI artifacts)
# ---------------------------------------------------------------------------

REG_HOST=""
REG_NAME=""
REG_DIGEST=""
REG_TOKEN=""

# Splits <host>/<name>@sha256:<hex> into REG_HOST, REG_NAME and REG_DIGEST.
# Anything else stops the script.
parse_artifact_ref() {
  local ref="$1"
  if [[ ! "${ref}" =~ ^([a-z0-9.-]+)/([a-z0-9]+([._-][a-z0-9]+)*(/[a-z0-9]+([._-][a-z0-9]+)*)*)@(sha256:[0-9a-f]{64})$ ]]; then
    log "ERROR: artifact must be <registry>/<name>@sha256:<64 hex>" >&2
    exit 2
  fi
  REG_HOST="${BASH_REMATCH[1]}"
  REG_NAME="${BASH_REMATCH[2]}"
  REG_DIGEST="${BASH_REMATCH[6]}"
}

# Reads the anonymous pull token that the registry offers in its
# WWW-Authenticate challenge. No credentials are sent at any point: a registry
# that only serves signed-in users fails here, which is what this check is for.
anonymous_token() {
  local probe="https://${REG_HOST}/v2/${REG_NAME}/manifests/$1"
  local headers="${WORK}/challenge.txt" code
  code="$(curl -sS -o /dev/null -D "${headers}" -w '%{http_code}' "${probe}")" || return 1
  if [ "${code}" = "200" ]; then
    REG_TOKEN=""
    return 0
  fi
  [ "${code}" = "401" ] || return 1
  local challenge realm service scope
  challenge="$(grep -i '^www-authenticate:' "${headers}" | head -n 1 | tr -d '\r')"
  realm="$(printf '%s' "${challenge}" | sed -n 's/.*realm="\([^"]*\)".*/\1/p')"
  service="$(printf '%s' "${challenge}" | sed -n 's/.*service="\([^"]*\)".*/\1/p')"
  scope="$(printf '%s' "${challenge}" | sed -n 's/.*scope="\([^"]*\)".*/\1/p')"
  [[ "${realm}" =~ ^https:// ]] || return 1
  REG_TOKEN="$(curl -fsS -G "${realm}" \
    --data-urlencode "service=${service}" \
    --data-urlencode "scope=${scope:-repository:${REG_NAME}:pull}" \
    | jq -r '.token // .access_token // empty')" || return 1
  [ -n "${REG_TOKEN}" ]
}

# registry_get <path under /v2/<name>/> <output file> [extra curl args...]
registry_get() {
  local path="$1" out="$2"
  shift 2
  local auth=()
  if [ -n "${REG_TOKEN}" ]; then
    auth=(-H "Authorization: Bearer ${REG_TOKEN}")
  fi
  # -L: blobs are served by a redirect to storage. curl does not send the
  # Authorization header to a different host after a redirect.
  curl -fsSL "${auth[@]}" "$@" -o "${out}" "https://${REG_HOST}/v2/${REG_NAME}/${path}"
}

# Fails unless the file's sha256 is the expected digest.
digest_matches() {
  local file="$1" digest="$2" actual
  actual="sha256:$(sha256sum "${file}" | cut -d ' ' -f 1)"
  [ "${actual}" = "${digest}" ]
}

cmd_artifact() {
  local kind="$1" ref="$2"
  local work="${WORK}"
  local title="Dev Container ${kind} (stages 3 and 5)"
  parse_artifact_ref "${ref}"
  local digest="${REG_DIGEST}"

  # Stage 3: manifest, annotations and config, read without credentials.
  if ! anonymous_token "${digest}"; then
    record "3: registry access" "FAIL" "-" "could not get an anonymous pull token"
    write_summary "${title}"
    exit 1
  fi
  if ! registry_get "manifests/${digest}" "${work}/manifest.json" \
      -H 'Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.oci.image.index.v1+json'; then
    record "3: manifest" "FAIL" "-" "could not read the manifest without credentials"
    write_summary "${title}"
    exit 1
  fi
  if ! digest_matches "${work}/manifest.json" "${digest}"; then
    record "3: manifest" "FAIL" "-" "the manifest does not match ${digest}"
    write_summary "${title}"
    exit 1
  fi

  # The artifact must be what the caller says it is. A Feature and a Template
  # are a single OCI manifest whose config media type is
  # application/vnd.devcontainers and whose layers are named
  # devcontainer-<kind>-<id>.tgz.
  local mt cfg_mt cfg_digest layer_count bad_titles
  mt="$(jq -r '.mediaType // empty' "${work}/manifest.json")"
  cfg_mt="$(jq -r '.config.mediaType // empty' "${work}/manifest.json")"
  cfg_digest="$(jq -r '.config.digest // empty' "${work}/manifest.json")"
  layer_count="$(jq -r '(.layers // []) | length' "${work}/manifest.json")"
  bad_titles="$(jq -r --arg prefix "devcontainer-${kind}-" \
    '[(.layers // [])[] | (.annotations["org.opencontainers.image.title"] // "") | select(startswith($prefix) | not)] | length' \
    "${work}/manifest.json")"
  if [ "${mt}" != "application/vnd.oci.image.manifest.v1+json" ] \
      || [ "${cfg_mt}" != "application/vnd.devcontainers" ] \
      || [ "${layer_count}" -lt 1 ] || [ "${bad_titles}" -ne 0 ]; then
    record "3: artifact type" "FAIL" "-" "not a Dev Container ${kind} (manifest ${mt:-?}, config ${cfg_mt:-?}, ${layer_count} layer(s))"
    write_summary "${title}"
    exit 1
  fi
  record "3: artifact type" "PASS" 0 "Dev Container ${kind}, ${layer_count} layer(s)"

  # The text that stage 3 searches: the raw manifest, every annotation decoded
  # (dev.containers.metadata is JSON stored as an escaped string) and the
  # config blob.
  {
    cat "${work}/manifest.json"
    printf '\n'
    jq -r '(.annotations // {}), (.layers[].annotations // {}) | to_entries[] | "\(.key)=\(.value)"' \
      "${work}/manifest.json"
  } > "${work}/stage3.txt"
  local scope="manifest, annotations and config"
  if [[ ! "${cfg_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] \
      || ! registry_get "blobs/${cfg_digest}" "${work}/config.blob" \
      || ! digest_matches "${work}/config.blob" "${cfg_digest}"; then
    record "3: config blob" "FAIL" "-" "could not read the config without credentials"
    scope="manifest and annotations"
  else
    cat "${work}/config.blob" >> "${work}/stage3.txt"
  fi
  local n
  n="$(count_hits "${work}/stage3.txt")"
  if [ "${n}" -eq 0 ]; then
    record "3: grep ${scope}" "PASS" 0 "read without credentials"
  else
    record "3: grep ${scope}" "FAIL" "${n}" "match in ${scope}"
  fi

  # Stage 5: download every layer, check its digest, unpack it and search
  # every file and every file name in it.
  local fsdir="${work}/fs"
  mkdir -p "${fsdir}"
  local i layer_digest layer_size layer_dir failed_layers=()
  for ((i = 0; i < layer_count; i++)); do
    layer_digest="$(jq -r --argjson i "${i}" '.layers[$i].digest' "${work}/manifest.json")"
    layer_size="$(jq -r --argjson i "${i}" '.layers[$i].size' "${work}/manifest.json")"
    layer_dir="${fsdir}/layer-${i}"
    mkdir -p "${layer_dir}"
    if [[ ! "${layer_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] \
        || [[ ! "${layer_size}" =~ ^[0-9]+$ ]] \
        || [ "${layer_size}" -gt "${ARTIFACT_MAX_LAYER_BYTES}" ] \
        || ! registry_get "blobs/${layer_digest}" "${work}/layer-${i}.tar" \
             --max-filesize "${ARTIFACT_MAX_LAYER_BYTES}" \
        || ! digest_matches "${work}/layer-${i}.tar" "${layer_digest}"; then
      failed_layers+=("layer ${i}: download")
      continue
    fi
    # GNU tar detects gzip by itself, drops leading "/" and refuses ".."
    # members. Owners and modes from the archive are not kept.
    if ! tar -x -f "${work}/layer-${i}.tar" -C "${layer_dir}" \
        --no-same-owner --no-same-permissions 2>"${work}/tar-err.txt"; then
      failed_layers+=("layer ${i}: unpack")
      continue
    fi
  done
  chmod -R u+rwX "${fsdir}"

  local file_count
  file_count="$(find "${fsdir}" -type f | wc -l | tr -d ' ')"
  if [ "${#failed_layers[@]}" -gt 0 ]; then
    record "5: files in ${kind}" "FAIL" "-" "could not read: $(join_list "${failed_layers[@]}")"
  elif [ "${file_count}" -eq 0 ]; then
    record "5: files in ${kind}" "FAIL" "-" "the layers hold no files"
  else
    local hit_paths=() total=0 line rc=0
    (cd "${fsdir}" && grep -r -c -I -i -E -e "${FORBIDDEN_PATTERN}" .) > "${work}/fs-grep.txt" 2>/dev/null || rc=$?
    while IFS= read -r line; do
      n="${line##*:}"
      [ "${n}" -gt 0 ] || continue
      total=$((total + n))
      line="${line%:*}"
      hit_paths+=("${line#./}")
    done < "${work}/fs-grep.txt"
    # File and directory names, so that a name alone is also caught.
    (cd "${fsdir}" && find . -mindepth 2 -print) > "${work}/names.txt"
    local name_hits=0
    name_hits="$(count_hits "${work}/names.txt")"
    if [ "${name_hits}" -gt 0 ]; then
      total=$((total + name_hits))
      hit_paths+=("${name_hits} file or directory name(s)")
    fi
    if [ "${rc}" -gt 1 ]; then
      record "5: files in ${kind}" "FAIL" "-" "some unpacked files could not be read"
    elif [ "${total}" -eq 0 ]; then
      record "5: files in ${kind}" "PASS" 0 "${file_count} files in ${layer_count} layer(s)"
    else
      record "5: files in ${kind}" "FAIL" "${total}" "files: $(join_list "${hit_paths[@]}")"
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
    artifact)
      [ $# -eq 3 ] || { log "Usage: $0 artifact {feature|template} <registry/name@sha256:...>" >&2; exit 2; }
      case "$2" in
        feature|template) ;;
        *) log "ERROR: artifact kind must be feature or template" >&2; exit 2 ;;
      esac
      require_pattern
      cmd_artifact "$2" "$3"
      ;;
    *)
      log "Usage: $0 {repo|manifest|image|artifact} ..." >&2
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
