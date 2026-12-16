# Local engines and collaboration

Open-BaoCode can start the [Codex app-server](https://developers.openai.com/codex/app-server/) over stdio. It runs a native Codex thread for each active local conversation. The chat history, permission prompts and agent reports stay in the desktop workspace.

## Set up

1. Install the [Codex CLI](https://developers.openai.com/codex/cli/) separately. The integration tests exercise `@openai/codex@0.174.0`. In Settings → Engines, check the detected executable. An explicit path can point to `codex.exe`, an npm `codex.cmd` or a macOS/Linux executable.
2. Open Settings → Channels. Sign in to ChatGPT here or configure a compatible Responses provider. The native process connects through a temporary loopback connection limited to the selected logical model and its compatible destinations. It uses the app's account selection, extra-credit preference, quota cooldowns and usage ledger. The app does not import a Codex login or copy global rule files.
3. Review automatic rule detection before sending a message. Selected model providers receive the relevant instructions. Each app-server process uses a private runtime directory, removed when it exits. It reads the chosen global rules from their original paths and leaves discovery of project `AGENTS.md` files to Codex. Personal CLI plugins and settings are not automatically synchronized.
4. Use the document button in the conversation header to view local instructions or change the engine and rule profile for that conversation. Switch when idle. Changes apply on the next message. The prompt view cannot reveal extra instructions managed by a CLI or provider.

## Routing

| Selection | Local behavior |
| --- | --- |
| ChatGPT and GPT over Responses | Prefer native Codex when available. Automatic mode falls back to the existing core when the executable is missing. An explicit Codex selection reports the missing CLI. |
| Claude, DeepSeek and Chat Completions | Use the configured Claude Code CLI or built-in engine. A Chat Completions endpoint alone cannot accept native Codex Responses. |
| Antigravity CLI account | Use the official agy ACP transport for eligible Pro and Ultra accounts. Direct subscription configurations are read-only. Open the archived channel, choose Open Antigravity ACP, sign in with the CLI and explicitly select the new model. |
| Oh My Pi | Choose a compatible API model in Settings → Models after installing the CLI. Check the executable in Settings → Engines. The desktop gateway limits each role to compatible API channels. OMP receives no subscription login. |
| Remote SSH and restricted bot sessions | Keep the existing remote or bot engine. Local personal rules are not forwarded to a remote project. |

Choose an engine in Settings → Models. Its rule file comes from Settings → Engines unless you select a different file in the model row. Choose **Follow engine** to clear that override. Previous per-model and provider overrides remain available on upgrade. If several old entries match one grouped model, check its row and choose a single value for the group. Conversation settings take precedence. Project-only mode skips the model's global file.

Only channels compatible with that engine participate in [failover](channel-routing.md). An endpoint marked as supplying a preset skips the local extension for that attempt. The next raw attempt restores the file. The project and required tool instructions remain in force. Context handoff between engines uses a bounded excerpt of visible history. A released Codex process starts a fresh thread with this history. Internal reasoning and CLI state are not handed to another agent.

## Oh My Pi on desktop

Desktop installers include a private OMP 19.6.1 SDK, Bun 1.4.5 and the native module for the installed architecture. Select Oh My Pi on a compatible API model. No global install or first-run package download is needed. Existing model choices and external paths are preserved.

To use an external version, set its executable under Settings → Engines. Clear the path to restore the bundled version. For the external SDK use the npm `omp` on macOS or Linux or `omp.cmd` on Windows with the matching SDK and a local Bun installation. A standalone binary or a different SDK version selects the limited RPC path, which still needs a compatible CLI. Compatibility mode also works with the private runtime. Missing or incomplete installations never silently switch to a global executable.

Settings → Engines → Oh My Pi lets you choose a logical model per role. Tasks and reviewers follow the current model by default. Advisor and task labels require an explicit selection and may cost extra. Native workers run inside their own parent conversation. Open the task to see messages, guide it or stop it. The SDK handles scheduling, compaction and native tools. Open-BaoCode checks model access, routing, templates and tool approvals.

Select individual `SKILL.md` files to load skills. Tools from extensions and MCP require explicit trust. Approval covers the entry file only. Executed code and dependencies can read files and use the network. Restricted mode disables the OMP shell, interactive terminal, language servers, extensions and MCP. It also restricts model requests, including retries, to eligible trusted channels.

### Protocols and retries

DeepSeek defaults to Claude Code. Select Oh My Pi in the model row to override it. Each SDK role uses a native codec for its own active API. A retry keeps that codec. The portable CLI path still uses the Messages adapter.

The SDK preserves [DeepSeek Chat tool history](https://api-docs.deepseek.com/guides/thinking_mode), [Messages signatures and encrypted blocks](https://platform.claude.com/docs/en/build-with-claude/thinking), [stateless Responses reasoning items](https://developers.openai.com/api/docs/guides/reasoning/) and [Gemini thought signatures](https://docs.cloud.google.com/gemini/platform/models/capabilities/thinking/thought-signatures). The desktop binds signed and encrypted history to the issuing channel and account. Plain DeepSeek Chat reasoning may move between explicitly trusted API channels for the same logical model. It stops if an issuer cannot be verified. Restore the original route or start a new conversation.

An empty Chat role event can precede an error. Automatic retry stops once an upstream returns reasoning, visible text or a tool call. Fast requests ask for priority. A service can return a different tier. OMP tasks, titles and summaries do not inherit the foreground Fast or persistent option.

### Storage and compatibility

Each native session uses its own temporary runtime and loopback capabilities. The desktop requests shutdown only from the daemon assigned to that runtime. Logs in `state/omp` may contain source and tool output. Resume requires a matching completed conversation, project, delegation, privacy scope and role configuration. A mismatch falls back to bounded desktop history. Desktop edits and native journal snapshots are reconciled by task and turn. Gaps and competing edits stay visible in the review.

The lightweight `bao_agent` engine remains available for existing conversations, remote helpers and installations without a CLI. Shared code belongs in `packages/bao_shared`. Import `conversation.dart` for storage and handoff, `encoding.dart` for codecs, and `system.dart` for local process, path and file index services. Legacy import paths remain available. The shared package has no dependency on an execution engine.

## Delegate a task

Enable session tools in the desktop settings. Ask the main agent to delegate a specific task, for example, “Use a Claude Code child to review the changes and report failures. Keep the implementation in the current Codex session.” Each child appears as a conversation, with its own model, engine, rule controls and approvals. The parent can receive the finished answer, an error or a request for user input.

`session_models` lists compatible engine names. `session_new` and `session_send` accept a model id, optional `engine` (`auto`, `codex`, `claude`, `builtin`, `agy`, `omp`) and `rules` (`auto`, `GPT`, `Claude`, `Gemini`, `OMP`, `builtin`, `none`). The tools check profile changes through the desktop approval path and accept no arbitrary file paths. When handing off across engines, use these workspace tools. Model-native child processes outside the workspace have their own lifecycles. Inspect interrupted work before retrying it. Some actions may already have completed.

## Independent review

After editing in a Codex conversation, ask “Have Claude Code independently review the changes you just made, without fixing anything.” The session tools need to be enabled. The native agent requests `session_new` with `engine: "claude"` and `handoff: {"type":"review","scope":"last_edit_turn","readOnly":true}`. No separate model classifies your request. Native tool choice can vary.

Check the request, files, model and eligible channels before approving. This requires Claude Code and a compatible Claude model API channel, which may charge for the request. Remove unrelated files from the approval. A read-only worker receives an isolated permission set and can only use `session_changes` to read its frozen versions. The review cannot guarantee authorship if another writer was active. Verify findings against the current files before acting.

By default the app selects the last completed user request with observed edits. If the checkout already held 60 and the edit set it to 90, the reviewer gets 60 → 90 even if HEAD held 30. Use `session_changes` with `scope: "history"` to select explicit `turns`. The separate `uncommitted` scope includes pre-existing changes. Missing evidence never expands a review to the whole working tree automatically.

A parent can have up to four active workspace assignments. A delegated session cannot start or forward another. Native subagents are managed separately. A local receipt tracks each dispatch. Interrupted work and uncertain deliveries are never replayed automatically. Look up a long reply with `session_read` and its `reportOffset`. See the [desktop guide](native-workflow.md) for scope limits and migration.

## Verify locally

Run `flutter pub get`. Set `OPEN_BAOCODE_CODEX_SMOKE` to the absolute path of the Codex executable and run the following command from the repository root.

```sh
flutter test --no-pub test/kernel/native_codex_cli_test.dart test/kernel/native_codex_session_test.dart test/workspace/session_tools_test.dart test/models/engine_route_test.dart test/models/model_plan_test.dart
```

The CLI test creates an isolated temporary home, project instructions and a local Responses server. The server asks for a synthetic child result and checks the follow-up request. It needs no account or paid model calls. The workspace tests exercise handoffs and failures with deterministic transport fixtures.

Set `OPEN_BAOCODE_CLAUDE_SMOKE` to an absolute Claude Code CLI path to exercise the concurrent CLI test. The CI version is 2.1.331.

```sh
flutter test --no-pub test/kernel/{parallel_sessions,channel_core}_test.dart test/models/{channel_routing,channel_session,codex}_test.dart
```

With both CLI paths set, run `flutter test --no-pub test/kernel/cross_engine_cli_test.dart test/kernel/review_cli_test.dart` to check bidirectional delegation. The mock servers return a real `session_new` tool call in each protocol and wait until both children are active before answering. The two parent windows must receive only their own child’s result.

These tests use synthetic settings, rules, accounts and loopback HTTP servers. They cover two agent windows in one project, model changes, independent worker reports, retries, private routing, preset handling, and coexisting account selections. They do not measure live provider billing.
