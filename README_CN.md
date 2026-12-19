# Open-BaoCode

[English](README.md) · [下载与更新](https://github.com/bakaninja9527/open-baocode/releases) · [反馈问题](https://github.com/bakaninja9527/open-baocode/issues) · [参与贡献](CONTRIBUTING.md)

Open-BaoCode 是由社区维护的桌面编程助手和 IDE，支持 Windows、macOS 和 Linux。你可以在一个工作区里切换编程代理、审阅改动、管理项目。欢迎提交 Issue 和 PR，一起修复问题、适配新模型。

## 配置模型

- 在「设置 → 渠道」添加供应商或订阅账号。给不同渠道的模型填入相同的统一模型名，聊天时就能从一个入口选用它们。可设置优先级、相对成本、信任和上游预设。
- 在「设置 → 内核」检查程序和全局规则文件。使用原生 Codex 需要单独安装 [Codex CLI](https://developers.openai.com/codex/cli/)。ChatGPT 和兼容 Responses 的 GPT 优先使用 Codex，Claude 和 DeepSeek 默认使用可用的 Claude Code 或内置内核，Antigravity 订阅使用官方 agy。
- 桌面安装包已包含 [Oh My Pi](docs/native-workflow.md#oh-my-pi) 和运行所需组件。在「设置 → 模型」为兼容的 API 模型选择它即可使用。也可以在「设置 → 内核」指定外部版本，清空路径即可恢复内置版。
- 在「设置 → 模型」选择每个模型的内核和全局规则。默认跟随内核，也能选择原始文件。切换兼容渠道时保留选择。上游自带预设时跳过本地扩展，项目规则仍然生效。

聊天标题栏的文档按钮可查看本地提示词、指定当前会话的渠道或开启隔离。开启会话工具后，可以对 Codex 说「让 Claude Code 独立审查刚才的修改」。核对文件和渠道后，审查会话按需读取冻结的差异，完成后自动回报。重试中断任务前请先检查已执行的操作。

[渠道接力和隐私设置](docs/channel-routing.md) · [每轮差异、审查与内核迁移](docs/native-workflow.md)

## 第一次使用

1. Open-BaoCode 使用独立的安装标识和数据目录。迁移前请先备份，首次使用时需配置账号。请勿让两个程序同时读写同一份数据库。
2. 发送前核对规则文件和渠道。常规模式下，组内兼容渠道可能收到对话历史及项目内容。处理私有代码时，先指定受信任渠道并开启项目或会话隔离。
3. 如需使用额外点数，在 ChatGPT 设置中主动开启。开关默认关闭，周限额和服务端限制仍然有效。
4. 仅从本仓库 Releases 手动更新。Windows 安装包未签名，macOS 使用临时签名且未经 Apple 公证。安装前请核对版本和校验值。

开发环境使用 Flutter 3.47.5、对应系统的桌面构建工具和项目指定的 Rust 工具链。先运行 `flutter pub get`，再执行 `flutter run -d windows`、`flutter run -d macos` 或 `flutter run -d linux`。

[构建与发布](docs/community-release.md)

## 开源协议

Open-BaoCode 是基于 BaoCode 修改的衍生版本（2026-12-16），按 [GPL-3.0-only](LICENSE) 分发，各组件保留其[原有许可及声明](NOTICE.md)。
