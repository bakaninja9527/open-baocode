import 'dart:async';

import 'package:bao_agent/bao_agent.dart' show defaultCoreSystemPrompt;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../ide/ide_button.dart';
import '../../ide/ide_input.dart';
import '../../ide/ide_menu.dart';
import '../../kernel/claude_code/claude_core_setting.dart';
import '../../kernel/claude_code/claude_path_setting.dart';
import '../../kernel/omp/omp_locator.dart';
import '../../models/model_providers.dart';
import '../../theme/workbench_theme.dart' show themeColors;
import 'global_rules_group.dart';
import 'omp_group.dart';
import '../../l10n/l10n.dart';
import '../../theme/codicons.dart';
import '../user_settings.dart';
import 'settings_dropdown.dart';
import 'settings_widgets.dart';

/// Settings → Built-in Core: customizes the system prompt of BaoCode's own
/// core (`claudeCode.core.systemPromptMode` and `claudeCode.core.systemPrompt`
/// in settings.json).
class BuiltinCoreSettingsPage extends StatefulWidget {
  const BuiltinCoreSettingsPage({
    super.key,
    this.settings,
    this.claudeStatus,
    this.store,
  });

  final Future<LocalClaudeStatus?> Function()? claudeStatus;
  final ModelProviders? store;

  /// settings.json; none under test, where choices are not kept.
  final UserSettings? settings;

  @override
  State<BuiltinCoreSettingsPage> createState() =>
      _BuiltinCoreSettingsPageState();
}

class _BuiltinCoreSettingsPageState extends State<BuiltinCoreSettingsPage> {
  final TextEditingController _controller = TextEditingController();
  final FocusNode _focus = FocusNode();
  String _committed = '';
  bool _defaultOpen = false;
  bool _copied = false;
  Timer? _copiedReset;

  UserSettings? get _settings => widget.settings;

  CoreSystemPrompt get _current => CoreSystemPrompt.parse(
    _settings?[CoreSystemPrompt.modeKey],
    _settings?[CoreSystemPrompt.textKey],
  );

  @override
  void initState() {
    super.initState();
    _syncFromSettings(force: true);
    _settings?.addListener(_onSettingsChanged);
    _focus.addListener(() {
      if (!_focus.hasFocus) _commitText();
    });
  }

  @override
  void didUpdateWidget(BuiltinCoreSettingsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.settings != widget.settings) {
      oldWidget.settings?.removeListener(_onSettingsChanged);
      widget.settings?.addListener(_onSettingsChanged);
      _syncFromSettings(force: !_focus.hasFocus);
    }
  }

  @override
  void dispose() {
    _settings?.removeListener(_onSettingsChanged);
    _copiedReset?.cancel();
    // Keep any edits not yet blurred when the page or dialog closes.
    final text = _controller.text;
    if (text != _committed) {
      final settings = _settings;
      if (settings != null) {
        scheduleMicrotask(() => unawaited(_writeText(settings, text)));
      }
    }
    _focus.dispose();
    _controller.dispose();
    super.dispose();
  }

  void _onSettingsChanged() {
    _syncFromSettings(force: false);
    if (mounted) setState(() {});
  }

  void _syncFromSettings({required bool force}) {
    final text = _current.text;
    if (force || (text != _committed && !_focus.hasFocus)) {
      _controller.text = text;
      _committed = text;
    }
  }

  void _write(String key, Object? value) {
    final settings = _settings;
    if (settings == null) return;
    unawaited(
      settings.update(key, value).catchError((Object error) {
        debugPrint('$key not kept: $error');
      }),
    );
  }

  static Future<void> _writeText(UserSettings settings, String text) => settings
      .update(CoreSystemPrompt.textKey, text.trim().isEmpty ? null : text)
      .catchError((Object error) {
        debugPrint('${CoreSystemPrompt.textKey} not kept: $error');
      });

  void _commitText() {
    final text = _controller.text;
    if (text == _committed) return;
    _committed = text;
    final settings = _settings;
    if (settings != null) unawaited(_writeText(settings, text));
  }

  void _selectMode(CoreSystemPromptMode mode) {
    _commitText();
    _write(
      CoreSystemPrompt.modeKey,
      mode == CoreSystemPromptMode.defaultPrompt ? null : mode.setting,
    );
  }

  void _loadDefault() {
    final text = defaultCoreSystemPrompt();
    _controller.text = text;
    _committed = text;
    final settings = _settings;
    if (settings != null) unawaited(_writeText(settings, text));
    setState(() {});
  }

  void _reset() {
    _controller.clear();
    _committed = '';
    _write(CoreSystemPrompt.textKey, null);
    _write(CoreSystemPrompt.modeKey, null);
    setState(() {});
  }

  Future<void> _copyDefault() async {
    await Clipboard.setData(ClipboardData(text: defaultCoreSystemPrompt()));
    if (!mounted) return;
    _copiedReset?.cancel();
    setState(() => _copied = true);
    _copiedReset = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  Widget _engineSettings(BuildContext context) {
    final l = context.l10n;
    final store = widget.store ?? ModelProviders.current;
    String label(ClaudeCore value) => value == ClaudeCore.cli
        ? l.generalSettingsClaudeCoreCli
        : l.generalSettingsClaudeCoreBuiltin;
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final core = _settings == null
            ? ClaudeCore.current()
            : ClaudeCore.parse(_settings?[ClaudeCore.settingKey]);
        return SettingsCard(
          children: [
            SettingsRow(
              label: l.engineFallback,
              trailing: SettingsDropdown(
                current: label(core),
                semanticLabel: l.engineFallback,
                entries: () => [
                  for (final value in ClaudeCore.values)
                    IdeMenuAction(
                      label(value),
                      checked: core == value,
                      onSelected: () =>
                          _write(ClaudeCore.settingKey, value.name),
                    ),
                ],
              ),
            ),
            if (!store.autoEngine)
              SettingsSwitchRow(
                label: l.engineMatch,
                value: false,
                onChanged: (yes) => store.setAutoEngine(yes),
              ),
            EngineFileRow(
              label: l.engineCli,
              path: store.codexPath ?? '',
              detected: store.codexExecutable ?? '',
              executable: true,
              onSave: store.setCodexPath,
            ),
            EngineFileRow(
              label: 'Oh My Pi',
              path: store.ompPath ?? '',
              detected: OmpBundle.fromEntry(store.ompExecutable ?? '') != null
                  ? '${l.ompBundled} ${OmpInstallation.supported}'
                  : store.ompExecutable ?? '',
              executable: true,
              invalidExecutable: store.ompExecutable == null,
              resetLabel: OmpBundle.requiredInBuild ? l.ompRestore : null,
              onSave: store.setOmpPath,
              missingLabel: l.ompMissingCli,
            ),
            if (widget.claudeStatus case final status?)
              _ClaudePathSetting(
                status: status,
                path: ClaudePathSetting.parse(
                  _settings?[ClaudePathSetting.settingKey],
                ),
                onChanged: (path) => _write(
                  ClaudePathSetting.settingKey,
                  path.isEmpty ? null : path,
                ),
              ),
          ],
        );
      },
    );
  }

  static String _modeLabel(AppLocalizations l10n, CoreSystemPromptMode mode) =>
      switch (mode) {
        CoreSystemPromptMode.defaultPrompt => l10n.builtinCoreModeDefault,
        CoreSystemPromptMode.append => l10n.builtinCoreModeAppend,
        CoreSystemPromptMode.replace => l10n.builtinCoreModeReplace,
      };

  static String _modeDetail(AppLocalizations l10n, CoreSystemPromptMode mode) =>
      switch (mode) {
        CoreSystemPromptMode.defaultPrompt => l10n.builtinCoreModeDefaultDetail,
        CoreSystemPromptMode.append => l10n.builtinCoreModeAppendDetail,
        CoreSystemPromptMode.replace => l10n.builtinCoreModeReplaceDetail,
      };

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final current = _current;
    final mode = current.mode;
    final modeName = _modeLabel(l10n, mode);
    final defaultPrompt = defaultCoreSystemPrompt();

    return SettingsPage(
      title: l10n.builtinCoreSettingsTitle,
      children: [
        if (widget.claudeStatus != null || widget.store != null) ...[
          _engineSettings(context),
          GlobalRulesGroup(store: widget.store ?? ModelProviders.current),
          OmpSettingsGroup(store: widget.store ?? ModelProviders.current),
        ],
        SettingsGroup(
          title: l10n.builtinCoreSystemPromptGroup,
          children: [
            SettingsRow(
              label: l10n.builtinCoreSystemPromptMode,
              description: mode == CoreSystemPromptMode.replace
                  ? _modeDetail(l10n, mode)
                  : null,
              trailing: SettingsDropdown(
                current: modeName,
                semanticLabel: l10n.builtinCoreSystemPromptModeLabel(modeName),
                entries: () => [
                  for (final value in CoreSystemPromptMode.values)
                    IdeMenuAction(
                      _modeLabel(l10n, value),
                      checked: value == mode,
                      onSelected: () => _selectMode(value),
                    ),
                ],
              ),
            ),
            if (mode != CoreSystemPromptMode.defaultPrompt)
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 12,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            mode == CoreSystemPromptMode.append
                                ? l10n.builtinCoreAppendLabel
                                : l10n.builtinCoreReplaceLabel,
                            style: SettingsText.label,
                          ),
                        ),
                        SettingsButtons(
                          children: [
                            if (mode == CoreSystemPromptMode.replace)
                              IdeButton(
                                label: l10n.builtinCoreLoadDefault,
                                secondary: true,
                                onPressed: _loadDefault,
                              ),
                            IdeButton(
                              label: l10n.builtinCoreResetDefault,
                              secondary: true,
                              onPressed: _reset,
                            ),
                          ],
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    IdeInputBox(
                      controller: _controller,
                      focusNode: _focus,
                      placeholder: mode == CoreSystemPromptMode.append
                          ? l10n.builtinCoreAppendPlaceholder
                          : l10n.builtinCoreReplacePlaceholder,
                      semanticsLabel: mode == CoreSystemPromptMode.append
                          ? l10n.builtinCoreAppendLabel
                          : l10n.builtinCoreReplaceLabel,
                      minLines: 8,
                      maxLines: 16,
                    ),
                  ],
                ),
              ),
          ],
        ),
        SettingsFolding(
          title: l10n.builtinCoreDefaultPromptTitle,
          description: l10n.builtinCoreDefaultPromptDescription,
          open: _defaultOpen,
          onToggle: () => setState(() => _defaultOpen = !_defaultOpen),
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: IdeButton(
                      label: _copied
                          ? l10n.builtinCoreCopiedDefault
                          : l10n.builtinCoreCopyDefault,
                      icon: _copied ? Codicons.check : Codicons.copy,
                      secondary: true,
                      onPressed: () => unawaited(_copyDefault()),
                    ),
                  ),
                  const SizedBox(height: 8),
                  SelectableText(defaultPrompt, style: SettingsText.path),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// The Claude Code to run: the path set (none for the newest found), and
/// under it the one that runs now, read again as the path changes.
class _ClaudePathSetting extends StatefulWidget {
  const _ClaudePathSetting({
    required this.path,
    required this.status,
    required this.onChanged,
  });

  final String? path;
  final Future<LocalClaudeStatus?> Function() status;
  final ValueChanged<String> onChanged;

  @override
  State<_ClaudePathSetting> createState() => _ClaudePathSettingState();
}

class _ClaudePathSettingState extends State<_ClaudePathSetting> {
  late Future<LocalClaudeStatus?> _status = widget.status();

  @override
  void didUpdateWidget(_ClaudePathSetting old) {
    super.didUpdateWidget(old);
    if (old.path != widget.path) _status = widget.status();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return SettingsRow(
      label: l10n.engineClaudePath,
      below: [
        FutureBuilder(
          future: _status,
          builder: (context, snapshot) {
            final (text, failed) = switch (snapshot.data) {
              _ when snapshot.connectionState != ConnectionState.done => (
                l10n.claudePathChecking,
                false,
              ),
              LocalClaudeFound(:final version?, downloaded: true) => (
                l10n.claudePathInUseDownloaded(version),
                false,
              ),
              LocalClaudeFound(:final path, :final version?) => (
                l10n.claudePathInUse(path, version),
                false,
              ),
              LocalClaudeFound(:final path) => (
                l10n.claudePathInUseUnknown(path),
                false,
              ),
              LocalClaudeMissing() => (l10n.claudePathMissing, false),
              LocalClaudeFailed(:final message) => (message, true),
              null => ('', false),
            };
            if (text.isEmpty) return const SizedBox.shrink();
            return SelectableText(
              text,
              style: failed
                  ? SettingsText.path.copyWith(
                      color: themeColors['errorForeground'],
                    )
                  : SettingsText.path,
            );
          },
        ),
      ],
      trailing: SettingsTextField(
        value: widget.path ?? '',
        hint: l10n.claudePathSettingHint,
        semanticLabel: 'Claude Code ${l10n.claudePathSetting}',
        width: 260,
        onSubmitted: widget.onChanged,
      ),
    );
  }
}
