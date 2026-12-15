# Open-BaoCode

[中文](README_CN.md) · [Releases](https://github.com/bakaninja9527/open-baocode/releases) · [Issues](https://github.com/bakaninja9527/open-baocode/issues) · [Contributing](CONTRIBUTING.md)

Open-BaoCode is a community-maintained coding assistant and IDE for Windows, macOS and Linux. Work with local agents, review edits and manage projects in one workspace. We welcome issues, pull requests and model compatibility fixes.

## Features

- [Use native Codex and delegate across engines](docs/community-engines.md). Configure defaults by provider or model and switch local conversations independently. Codex CLI is a separate installation.
- ChatGPT users can opt in to spending available credits after the five-hour window fills. Server limits and weekly restrictions still apply.
- Select global instructions by model, provider or family. Review detected files in Settings → Models before sending project context to a provider. The prompt viewer shows local instructions available to the active engine.
- Settings and accounts are stored in a separate data directory. Back up your existing workspace before migration. Only one instance should write to a database.
- Updates are manual through GitHub Releases. Usage reports are kept locally. Windows packages are unsigned and macOS builds use ad hoc signing without notarization.

## Build and contribute

Use Flutter 3.47.5, the host desktop build tools and the Rust version in packages/bao_iroh/rust. Run `flutter pub get`, then `flutter run -d windows`, `flutter run -d macos` or `flutter run -d linux`. See [release instructions](docs/community-release.md) for SSH helpers, dependencies and platform limits.

## License

Open-BaoCode is a modified version of BaoCode (2026-12-16) under [GPL-3.0-only](LICENSE), with [component notices](NOTICE.md).
