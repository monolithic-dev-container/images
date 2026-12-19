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
