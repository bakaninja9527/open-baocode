# Open-BaoCode

[中文](README_CN.md) · [Releases](https://github.com/bakaninja9527/open-baocode/releases) · [Issues](https://github.com/bakaninja9527/open-baocode/issues) · [Contributing](CONTRIBUTING.md)

Open-BaoCode is an independent community fork of [BaoCode](https://github.com/baocode-dev/baocode), a Flutter desktop coding assistant and IDE for Windows, macOS and Linux. We welcome public pull requests, reproducible bug reports and compatibility fixes for new models. The upstream team does not publish or support these builds.

## What changes here

- [Use native Codex and delegate across engines](docs/community-engines.md). Configure defaults by provider or model and switch local conversations independently. Codex CLI is a separate installation.

- ChatGPT users can opt in to spending available credits after the five-hour window fills. Server limits and weekly restrictions still apply.
- Select global instructions by model, provider or family. Review detected files in Settings → Models before sending project context to a provider. The prompt viewer shows local instructions available to the active engine.
- The community app has its own installation identity and data directory. Back up existing data first. Sign in again in the new app. Avoid pointing both applications at a live shared database.
- Updates are manual through GitHub Releases. No upstream update key or automatic telemetry is used. Windows packages are unsigned and macOS builds use ad hoc signing without notarization.

## Build and contribute

Use Flutter 3.47.5, the host desktop build tools and the Rust version in packages/bao_iroh/rust. Run `flutter pub get`, then `flutter run -d windows`, `flutter run -d macos` or `flutter run -d linux`. See [release instructions](docs/community-release.md) for SSH helpers, dependencies and platform limits.

Released under [GNU GPL v3](LICENSE). See [NOTICE](NOTICE.md) for credits and modification history. Historical design documents, website sources and release notes describe upstream behavior unless updated here.
