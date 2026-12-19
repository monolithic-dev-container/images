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

`.github/workflows/verify-published.yml` checks what is already public from a fresh runner with no registry credentials: the repository history and files, the image manifest and labels, and, for each architecture, the layer history and selected files inside the image. It is started by hand (`workflow_dispatch`) with the image pinned by index digest. The word list it searches for is read from the `FORBIDDEN_PATTERN` repository secret and is not stored in this repository. The logs show only counts, PASS/FAIL and where the hits are.
