# Open-BaoCode

[中文](README_CN.md) · [Releases](https://github.com/bakaninja9527/open-baocode/releases) · [Issues](https://github.com/bakaninja9527/open-baocode/issues) · [Contributing](CONTRIBUTING.md)

Open-BaoCode is a community-maintained coding assistant and IDE for Windows, macOS and Linux. Work with local agents, review edits and manage projects in one workspace. We welcome issues, pull requests and model compatibility fixes.

## Features

- [Use native Codex and delegate across engines](docs/community-engines.md). Choose an engine per model or override it in a conversation. Codex CLI is a separate installation.
- [Review a previous edit](docs/community-engines.md#independent-review) in Claude Code from a Codex conversation. Select files before sending the recorded versions. The review flags missing evidence and files that changed again.
- Desktop installers include Oh My Pi and its runtime. Select it for a compatible API model to use native tasks, interactive terminals or language services. Settings → Engines accepts an external executable. Clear its path to restore the bundled version. Antigravity subscriptions use the official CLI.
- ChatGPT users can opt in to spending available credits after the five-hour window fills. Server limits and weekly restrictions still apply.
- [Group channels by model](docs/channel-routing.md), order compatible endpoints, or pin a conversation to one. Enable project or conversation restrictions before sending private code. Shared routing may send conversation history to any compatible channel in the group.
- Configure global files in Settings → Engines. Models inherit their engine’s file unless you choose a different file in Settings → Models. Channels with a server preset skip the local extension and retain project instructions. The prompt viewer shows instructions the desktop can inspect.
- Settings and accounts are stored in a separate data directory. Back up your existing workspace before migration. Only one instance should write to a database.
- Updates are manual through GitHub Releases. Usage reports are kept locally. Windows packages are unsigned and macOS builds use ad hoc signing without notarization.

## Build and contribute

Use Flutter 3.47.5, the host desktop build tools and the Rust version in packages/bao_iroh/rust. Run `flutter pub get`, then `flutter run -d windows`, `flutter run -d macos` or `flutter run -d linux`. See [release instructions](docs/community-release.md) for SSH helpers, dependencies and platform limits.

## License

Open-BaoCode is a modified version of BaoCode (2026-12-16) under [GPL-3.0-only](LICENSE), with [component notices](NOTICE.md).
