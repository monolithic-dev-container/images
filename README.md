# monolithic-dev-container/images

Multi-architecture base container images (`linux/amd64`, `linux/arm64`) for Monolithic Dev Container environments.

## Image

- Registry: `ghcr.io/monolithic-dev-container/base`
- Platforms: `linux/amd64`, `linux/arm64`

## Usage

Pin by digest in your downstream `Dockerfile`:

```dockerfile
FROM ghcr.io/monolithic-dev-container/base@sha256:<digest>
```

## What is in the image, and what comes from Features

The image holds what every setup (VS Code on a Mac, Docker Compose on Linux, a Kubernetes Pod) needs: the OS and its tools, the user `mdc` (UID and GID 10000), s6-overlay, supervisord, process-compose, mise, and the log forwarder. Parts that only some setups need are [Features](https://github.com/monolithic-dev-container/features); add the ones you use to `devcontainer.json`:

| Part | Feature |
| --- | --- |
| code-server | `ghcr.io/monolithic-dev-container/features/code-server` |
| SSH server | `ghcr.io/monolithic-dev-container/features/sshd` |
| Docker CLI and the relay of the host's Docker socket | `ghcr.io/monolithic-dev-container/features/docker-socket` |
| Encrypted directories (gocryptfs, age, autofs, `crypt-*`) | `ghcr.io/monolithic-dev-container/features/encrypted-dirs` |
| Wiring of repositories the host bind-mounts | `ghcr.io/monolithic-dev-container/features/host-repos` |

Up to `v0.2.0-rc1` the image carried all but the SSH server itself.

## Services: Features and your own snippets (contract 1)

The image writes its contract version to `/etc/mdc/contract` (an integer, now `1`). A Dev Container Feature that relies on the layout below checks this number in its `install.sh` and stops the build when the base is older than it needs. The number goes up only when this layout changes in a way that breaks Features.

supervisord and process-compose read service definitions from two places, in this order. A later file overrides the same section or process of an earlier one.

| | Written by Features at build time | Kept in your repository (`/home/$UNAME/$MDC_REPO_ROOT`) |
| --- | --- | --- |
| supervisord | `/etc/supervisor/features.d/*.conf` | `workloads/supervisord/conf.d/*.conf` |
| process-compose | `/etc/process-compose/features.d/*.yaml` | `workloads/process-compose/*.yaml` |
| s6 (root services and init steps) | `/etc/s6-overlay/s6-rc.d/<name>/` plus `/etc/s6-overlay/s6-rc.d/user/contents.d/<name>` | — |

A Feature that adds an s6 service may depend on the base's `docker-entrypoint` oneshot (`dependencies.d/docker-entrypoint`). Features must work from files in the image alone: `entrypoint`, `mounts`, `capAdd`, `privileged` and lifecycle commands in `devcontainer-feature.json` take effect only when a container is started from `devcontainer.json`, not when the image runs elsewhere (for example in a Kubernetes Pod).

- supervisord reads `/etc/supervisor/mdc-layered.conf`, which pulls both places in with `[include]` (environment variables are expanded in the `files` value). To change one value of a Feature's service for yourself, put the same `[program:<name>]` section with only that key in your `conf.d`.
- process-compose is started with `-f /etc/process-compose/seed.yaml`, then each Feature file, then each of your files, in name order.
- Both are chosen again every time the service starts (`mdc-supervisord-config`, `mdc-process-compose-files`). After you edit a snippet, restart the service: `s6-svc -r /run/service/supervisord` or `s6-svc -r /run/service/process-compose`.
- Safe mode: when the layered supervisord configuration cannot be loaded, supervisord starts with `/etc/supervisor/mdc-safe.conf`, which reads only `/etc/supervisor/safe.d/*.conf` (Features that give you an editor put a snippet there). When your process-compose files cannot be loaded together, they are left out and only the seed and Feature files are used. The container log says `SAFE MODE` and names the file that failed.
- Legacy layout: if your repository has `workloads/supervisord/project.conf`, supervisord uses that single file as before and reads neither the Feature snippets nor `conf.d`. Remove `project.conf` to switch to the layered form. A legacy `workloads/process-compose/project.yaml` is simply one of your files and is layered on top of the Features.

## Checking that the container finished starting

A failed start shows only in the container log: `docker compose up -d` and the Dev Containers extension still report success. `mdc-check-startup` tells whether the start finished: it waits until the s6-overlay services `supervisord` and `process-compose` are up and every supervisord program has left `STARTING`, then exits 0 only when every program is `RUNNING`. Otherwise it lists what is down or not running and exits 1. Run it at the end of your post-attach step so that the steps after it stop. It talks to supervisord, so run it as root or as a user in the `supervisor` group. `MDC_STARTUP_S6_WAIT_SEC` (default 90) and `MDC_STARTUP_SUPERVISOR_WAIT_SEC` (default 60) set how long it waits.

## License

MIT License. See [LICENSE](LICENSE).

## Verification

`.github/workflows/verify-published.yml` checks what is already public from a fresh runner with no registry credentials. The word list it searches for is read from the `FORBIDDEN_PATTERN` secret and is not stored in any repository. The logs show only counts, PASS/FAIL and where the hits are.

| Kind | Stages |
| --- | --- |
| `image` (container image) | 1-2 repository history and files, 3 manifest and labels, 4 layer history and 5 selected files, per architecture |
| `feature`, `template` (Dev Container Feature or Template) | 1-2 repository history and files, 3 manifest, annotations and config, 5 every file and file name in the tar layer. Stage 4 does not apply: these artifacts have no layer history |

The base image is checked by hand (`workflow_dispatch`) with the image pinned by index digest.

Other repositories of this organization call it as a reusable workflow, pinned by full commit SHA. Stages 1-2 then check the calling repository. An empty `artifact` runs stages 1-2 only.

```yaml
jobs:
  verify-published:
    uses: monolithic-dev-container/images/.github/workflows/verify-published.yml@<full commit SHA>
    with:
      kind: feature            # image, feature or template
      artifact: ghcr.io/monolithic-dev-container/features/<id>@sha256:<64 hex>
    secrets: inherit           # passes FORBIDDEN_PATTERN
```

`.github/workflows/selftest-verify-published.yml` tests the checker itself against public artifacts of the `devcontainers` organization with test patterns.
