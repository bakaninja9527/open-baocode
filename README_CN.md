# Open-BaoCode

[English](README.md) · [下载与更新](https://github.com/bakaninja9527/open-baocode/releases) · [反馈问题](https://github.com/bakaninja9527/open-baocode/issues) · [参与贡献](CONTRIBUTING.md)

Open-BaoCode 是基于 [BaoCode](https://github.com/baocode-dev/baocode) 独立维护的桌面编程助手和 IDE，支持 Windows、macOS 和 Linux。社区分支专注修复影响日常使用的问题、适配模型接口，欢迎提交 PR 和 Issue。上游团队不负责本分支的发布和支持。

## 第一次使用

1. 在原版设置里确认数据目录，退出应用并备份。社区版使用独立安装标识和数据目录，首次使用需要重新配置账号。请勿让两个程序同时读写同一份数据库。
2. 在「设置 → 模型」确认自动识别的规则路径。手动指定的单模型、供应商、系列规则依次优先，项目规则保留。规则内容可能随请求发送给对应供应商。聊天标题栏可查看本地内核能提供的提示词，外部服务隐藏指令不可见。
3. 如需使用额外点数，在 ChatGPT 设置中主动开启。开关默认关闭，周限额和服务端限制仍然有效。
4. 仅从本仓库 Releases 手动更新。Windows 安装包未签名，macOS 使用临时签名且未经 Apple 公证。安装前请核对版本和校验值。

开发环境使用 Flutter 3.47.5、对应系统的桌面构建工具和项目指定的 Rust 工具链。先运行 `flutter pub get`，再执行 `flutter run -d windows`、`flutter run -d macos` 或 `flutter run -d linux`。

[构建与发布](docs/community-release.md) · [GPL-3.0 许可证](LICENSE) · [原作者及变更说明](NOTICE.md)。历史设计文档、站点源文件和旧发行说明保留上游记录。
