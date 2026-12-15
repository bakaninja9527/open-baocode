# 桌面内核与变更审查

本轮工作分四步验收。

1. 停用旧 Google 订阅转发，保留官方 ACP 登录。检查新旧配置、启动、额度刷新、图片、后台和 SSH。
2. 在现有变更快照上记录每轮来源、链条断点、原生补丁和验证结果。验证撤销与自动保留互不干扰。
3. 增加可选 OMP 适配器。验证进程隔离、渠道、规则、权限、取消和重启。
4. 复用会话工具交接冻结版本。验证原生跨内核审查、只读边界、报告回传及双平台安装包。

## Google 渠道

旧版 Antigravity 渠道仅供查看。设置 → 渠道，打开旧条目，选择 Antigravity ACP。在原生 CLI 中登录，刷新后按可用模型重新选择。原来的会话记录和渠道设置保留。旧订阅不能再用于模型发现、图片、后台请求、角色映射或渠道接力。引用旧渠道的角色和默认图片模型需要手动重选。回退应用版本可能重新启用旧协议。

ACP 使用官方 `agy` 可执行文件。可用模型、登录和用量以 CLI 的实际返回为准，客户端不按套餐名称拦截 Pro 或 Ultra。外部终端换号后请刷新模型列表。无法识别的账户或余额保持未知。客户端只缓存展示信息，不读取或迁移 CLI 的登录凭据。应用中切换账户会丢弃预热进程和旧查询的过期结果。

Google API、转发服务和第三方试点分别计费。Open-BaoCode 不把 ACP 作为通用推理接口，也不把 Google 或 Claude 的订阅登录交给其他内核。第三方试点的应用、账户资格、共享月度额度和截止日期见 [Google AI Connect](https://ai.dev/connect)。另见 [Antigravity FAQ](https://antigravity.google/docs/faq/)、[套餐](https://antigravity.google/docs/plans/) 和 [ACP](https://antigravity.google/docs/ide/extensions/acp/)。
