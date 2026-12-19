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
