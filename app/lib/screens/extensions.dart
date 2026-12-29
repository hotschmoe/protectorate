import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../api/api.g.dart';
import '../chat.dart';
import '../icons.dart';
import '../scope.dart';
import '../theme.dart';
import '../widgets.dart';

/// Installed hub extensions: install, inspect sandbox policy, run with JSON input, and remove.
class ExtensionsScreen extends StatefulWidget {
  const ExtensionsScreen({super.key});

  @override
  State<ExtensionsScreen> createState() => _ExtensionsScreenState();
}

class _ExtensionsScreenState extends State<ExtensionsScreen> {
  static final RegExp _nameRe = RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$');

  List<ExtensionInfo>? _extensions;
  String? _loadedFor;
  int _listGen = 0;
  bool _refreshing = false;
  bool _refreshQueued = false;
  String? _error;

  bool _installingOpen = false;
  bool _installBusy = false;
  bool _startUi = true;
  final _nameCtl = TextEditingController();
  final _sourceDirCtl = TextEditingController();

  final Set<String> _openRun = {};
  final Set<String> _confirmRemove = {};
  final Set<String> _removing = {};
  final Set<String> _running = {};
  final Map<String, TextEditingController> _inputCtls = {};
  final Map<String, String> _runErrors = {};
  final Map<String, RunExtensionResult> _runResults = {};

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final app = AppScope.of(context);
    final key = '${app.hubUrl}|${app.hubToken}|${app.hub.label.startsWith('Fake')}';
    if (_loadedFor != key) {
      _loadedFor = key;
      _listGen++;
      _extensions = null;
      _error = null;
      _pruneState(const {});
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _loadedFor == key) {
          unawaited(_refresh(silent: true));
        }
      });
    }
  }

  @override
  void dispose() {
    _nameCtl.dispose();
    _sourceDirCtl.dispose();
    for (final c in _inputCtls.values) {
      c.dispose();
    }
    super.dispose();
  }

  static String _extKey(ExtensionInfo ext) => '${ext.name}@${ext.generation}';

  TextEditingController _inputFor(String key) =>
      _inputCtls.putIfAbsent(key, () => TextEditingController(text: '{}'));

  void _pruneState(Set<String> valid) {
    _openRun.removeWhere((n) => !valid.contains(n));
    _confirmRemove.removeWhere((n) => !valid.contains(n));
    _removing.removeWhere((n) => !valid.contains(n));
    _running.removeWhere((n) => !valid.contains(n));
    _runErrors.removeWhere((n, _) => !valid.contains(n));
    _runResults.removeWhere((n, _) => !valid.contains(n));
    final deadCtls = _inputCtls.keys.where((n) => !valid.contains(n)).toList();
    for (final n in deadCtls) {
      _inputCtls.remove(n)?.dispose();
    }
  }

  Future<void> _refresh({bool silent = false}) async {
    if (_refreshing) {
      _refreshQueued = true;
      return;
    }
    final app = AppScope.of(context);
    final gen = _listGen;
    setState(() {
      _refreshing = true;
      if (!silent) _error = null;
    });
    try {
      final res = await app.hub.listExtensions();
      if (!mounted) return;
      if (gen == _listGen) {
        final valid = {for (final e in res.extensions) _extKey(e)};
        setState(() {
          _extensions = res.extensions;
          _error = null;
          _pruneState(valid);
        });
        if (!silent) app.say('Refreshed extensions');
      }
    } catch (e) {
      if (!mounted) return;
      if (gen == _listGen) {
        setState(() {
          _error = e is StateError ? e.message : '$e';
        });
      }
    } finally {
      if (mounted) {
        setState(() => _refreshing = false);
        if (_refreshQueued) {
          _refreshQueued = false;
          unawaited(_refresh(silent: true));
        }
      }
    }
  }

  Future<void> _install() async {
    if (_installBusy) return;
    final app = AppScope.of(context);
    final name = _nameCtl.text.trim();
    final sourceDir = _sourceDirCtl.text.trim();
    if (name.isEmpty) {
      app.say('Extension name is required', level: Level.warn);
      return;
    }
    if (!_nameRe.hasMatch(name)) {
      app.say(
        'Extension name must match ^[a-z0-9][a-z0-9_-]{0,63}\$',
        level: Level.warn,
      );
      return;
    }
    if (sourceDir.isEmpty) {
      app.say('Source directory is required', level: Level.warn);
      return;
    }
    setState(() => _installBusy = true);
    try {
      await app.hub.installExtension(InstallExtensionRequest(
        name: name,
        sourceDir: sourceDir,
        startUi: _startUi,
      ));
      if (!mounted) return;
      _listGen++;
      _nameCtl.clear();
      _sourceDirCtl.clear();
      setState(() {
        _installingOpen = false;
        _startUi = true;
        _installBusy = false;
      });
      app.say('Installed extension $name');
      unawaited(_refresh(silent: true));
    } catch (e) {
      if (!mounted) return;
      setState(() => _installBusy = false);
      app.say(e is StateError ? e.message : '$e', level: Level.alarm);
    }
  }

  Future<void> _remove(ExtensionInfo ext) async {
    final key = _extKey(ext);
    if (_removing.contains(key)) return;
    final app = AppScope.of(context);
    setState(() {
      _confirmRemove.remove(key);
      _removing.add(key);
    });
    try {
      await app.hub.removeExtension(ext.name);
      if (!mounted) return;
      _listGen++;
      app.say('Removed extension ${ext.name}');
      setState(() {
        _removing.remove(key);
        _extensions = _extensions?.where((e) => _extKey(e) != key).toList();
        _pruneState({for (final e in _extensions ?? const <ExtensionInfo>[]) _extKey(e)});
      });
      unawaited(_refresh(silent: true));
    } catch (e) {
      if (!mounted) return;
      setState(() => _removing.remove(key));
      app.say(e is StateError ? e.message : '$e', level: Level.alarm);
    }
  }

  Future<void> _run(ExtensionInfo ext) async {
    final key = _extKey(ext);
    if (_running.contains(key)) return;
    final app = AppScope.of(context);
    final raw = _inputFor(key).text.trim();
    Object? parsed;
    if (raw.isEmpty) {
      parsed = <String, Object?>{};
    } else {
      try {
        parsed = jsonDecode(raw);
      } on FormatException catch (e) {
        setState(() => _runErrors[key] = 'Invalid JSON input: ${e.message}');
        return;
      }
      if (raw == 'null' || parsed == null) {
        setState(() => _runErrors[key] = 'JSON input cannot be null; use {} for empty input.');
        return;
      }
    }
    setState(() {
      _running.add(key);
      _runErrors.remove(key);
      _runResults.remove(key);
    });
    try {
      final res = await app.hub.runExtension(ext.name, input: parsed);
      if (!mounted) return;
      setState(() {
        _running.remove(key);
        _runResults[key] = res;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _running.remove(key);
        _runErrors[key] = e is StateError ? e.message : '$e';
      });
    }
  }

  void _openPreview(AppScope app, String previewName) {
    final match = app.state.previews.where((x) => x.name == previewName).firstOrNull;
    if (match != null && app.openPreview != null) {
      app.openPreview!(match.id);
    } else {
      app.go(Screen.previews);
      if (match == null) {
        app.say('Preview "$previewName" is not currently running', level: Level.warn);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = pal(context);
    final exts = _extensions;

    return ListView(
      padding: const EdgeInsets.symmetric(vertical: 16),
      children: [
        Buttons([
          Btn(
            _installingOpen ? 'Close form' : 'Install extension',
            kind: _installingOpen ? BtnKind.ghost : BtnKind.primary,
            glyph: Glyph.extensions,
            onTap: () => setState(() => _installingOpen = !_installingOpen),
          ),
          Btn(
            _refreshing ? 'Refreshing...' : 'Refresh',
            onTap: _refreshing ? null : () => unawaited(_refresh()),
          ),
        ]),
        if (_installingOpen) ...[
          const SizedBox(height: 12),
          Panel(
            title: 'Install extension',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Label('Name'),
                const SizedBox(height: 4),
                Field(
                  controller: _nameCtl,
                  hint: 'lint-check, metrics-board, ...',
                  mono: true,
                  enabled: !_installBusy,
                ),
                const SizedBox(height: 10),
                const Label('Source directory on hub'),
                const SizedBox(height: 4),
                Field(
                  controller: _sourceDirCtl,
                  hint: '/home/user/extensions/my-ext',
                  mono: true,
                  enabled: !_installBusy,
                ),
                const SizedBox(height: 10),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Btn(
                    'Start UI preview',
                    dense: true,
                    active: _startUi,
                    tooltip: 'Register and start the extension UI directory as a preview when present',
                    onTap: _installBusy ? null : () => setState(() => _startUi = !_startUi),
                  ),
                ),
                const SizedBox(height: 12),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Btn(
                    _installBusy ? 'Installing...' : 'Install',
                    kind: BtnKind.primary,
                    onTap: _installBusy ? null : () => unawaited(_install()),
                  ),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 14),
        if (_error != null) ...[
          Panel(
            accent: p.alarm,
            child: Row(
              children: [
                Icon16(Glyph.alert, color: p.alarm, size: 15),
                const SizedBox(width: 10),
                Expanded(child: T('Could not load extensions: $_error', color: p.alarm, maxLines: 3)),
                const SizedBox(width: 10),
                Btn('Retry', dense: true, onTap: () => unawaited(_refresh())),
              ],
            ),
          ),
          const SizedBox(height: 14),
        ],
        if (exts == null && _error == null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 24),
            child: T('Loading extensions...', color: p.faint),
          )
        else if (exts != null && exts.isEmpty)
          const EmptyState(
            'No extensions installed',
            glyph: Glyph.extensions,
            detail: 'Install a local extension directory above to run sandboxed tools or link UI previews.',
          )
        else if (exts != null)
          for (var i = 0; i < exts.length; i++) ...[
            if (i > 0) const SizedBox(height: 12),
            _ExtensionCard(
              ext: exts[i],
              runOpen: _openRun.contains(_extKey(exts[i])),
              confirmingRemove: _confirmRemove.contains(_extKey(exts[i])),
              removing: _removing.contains(_extKey(exts[i])),
              running: _running.contains(_extKey(exts[i])),
              inputController: _inputFor(_extKey(exts[i])),
              runError: _runErrors[_extKey(exts[i])],
              runResult: _runResults[_extKey(exts[i])],
              onCopySha: () {
                unawaited(Clipboard.setData(ClipboardData(text: exts[i].sha256)));
                app.say('Copied sha256 for ${exts[i].name}');
              },
              onOpenPreview: exts[i].previewName != null && exts[i].previewName!.isNotEmpty
                  ? () => _openPreview(app, exts[i].previewName!)
                  : null,
              onToggleRun: () => setState(() {
                final key = _extKey(exts[i]);
                if (!_openRun.remove(key)) _openRun.add(key);
              }),
              onRun: () => unawaited(_run(exts[i])),
              onAskRemove: () => setState(() => _confirmRemove.add(_extKey(exts[i]))),
              onCancelRemove: () => setState(() => _confirmRemove.remove(_extKey(exts[i]))),
              onConfirmRemove: () => unawaited(_remove(exts[i])),
            ),
          ],
      ],
    );
  }
}

class _ExtensionCard extends StatelessWidget {
  const _ExtensionCard({
    required this.ext,
    required this.runOpen,
    required this.confirmingRemove,
    required this.removing,
    required this.running,
    required this.inputController,
    this.runError,
    this.runResult,
    required this.onCopySha,
    this.onOpenPreview,
    required this.onToggleRun,
    required this.onRun,
    required this.onAskRemove,
    required this.onCancelRemove,
    required this.onConfirmRemove,
  });

  final ExtensionInfo ext;
  final bool runOpen;
  final bool confirmingRemove;
  final bool removing;
  final bool running;
  final TextEditingController inputController;
  final String? runError;
  final RunExtensionResult? runResult;
  final VoidCallback onCopySha;
  final VoidCallback? onOpenPreview;
  final VoidCallback onToggleRun;
  final VoidCallback onRun;
  final VoidCallback onAskRemove;
  final VoidCallback onCancelRemove;
  final VoidCallback onConfirmRemove;

  static String _formatTimeout(int ms) {
    if (ms >= 1000 && ms % 1000 == 0) return '${ms ~/ 1000}s';
    return '${ms}ms';
  }

  static String _shortSha(String sha) =>
      sha.length > 12 ? '${sha.substring(0, 12)}...' : sha;

  static String _prettyJson(Object? value) {
    if (value == null) return '';
    try {
      return const JsonEncoder.withIndent('  ').convert(value);
    } catch (_) {
      return '$value';
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = pal(context);
    final result = runResult;
    final prettyOutput = result?.output == null ? '' : _prettyJson(result!.output);

    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        T(ext.name, weight: FontWeight.w600, size: kBody),
                        Pill('v${ext.version}', color: p.accent, mono: true),
                        Pill('gen ${ext.generation}', color: p.dim, mono: true),
                        Hover(
                          onTap: onCopySha,
                          tooltip: 'Copy sha256:\n${ext.sha256}',
                          builder: (c, hot, down, focus) => Pill(
                            'sha256:${_shortSha(ext.sha256)}',
                            color: hot ? p.fg : p.dim,
                            mono: true,
                          ),
                        ),
                      ],
                    ),
                    if (ext.description.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      T(ext.description, color: p.dim, maxLines: 3),
                    ],
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Pill('timeout ${_formatTimeout(ext.timeoutMs)}', color: p.dim, mono: true),
                        Pill('mem ${bytes(ext.memoryMaxBytes)}', color: p.dim, mono: true),
                        Pill(
                          ext.network ? 'net: on' : 'net: off',
                          color: ext.network ? p.warn : p.ok,
                          dot: true,
                        ),
                        if (ext.allowSleeves) Pill('allow_sleeves', color: p.info),
                        for (final scope in ext.scopes)
                          Pill(scope, color: p.dim, mono: true),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Buttons([
                if (onOpenPreview != null)
                  Btn(
                    'UI preview',
                    dense: true,
                    glyph: Glyph.previews,
                    tooltip: 'Open preview ${ext.previewName}',
                    onTap: onOpenPreview,
                  ),
                Btn(
                  runOpen ? 'Hide run' : 'Run',
                  dense: true,
                  active: runOpen,
                  glyph: Glyph.terminal,
                  onTap: onToggleRun,
                ),
                if (confirmingRemove) ...[
                  Btn(
                    removing ? 'Removing...' : 'Confirm remove',
                    dense: true,
                    kind: BtnKind.danger,
                    onTap: removing ? null : onConfirmRemove,
                  ),
                  Btn(
                    'Cancel',
                    dense: true,
                    kind: BtnKind.ghost,
                    onTap: removing ? null : onCancelRemove,
                  ),
                ] else
                  Btn(
                    removing ? 'Removing...' : 'Remove',
                    dense: true,
                    kind: BtnKind.danger,
                    glyph: Glyph.close,
                    onTap: removing ? null : onAskRemove,
                  ),
              ]),
            ],
          ),
          if (runOpen) ...[
            const SizedBox(height: 12),
            Container(height: 1, color: p.line),
            const SizedBox(height: 12),
            const Label('JSON input'),
            const SizedBox(height: 4),
            Field(
              controller: inputController,
              mono: true,
              multiline: true,
              enabled: !running,
              hint: '{}',
            ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: Btn(
                running ? 'Running...' : 'Run',
                kind: BtnKind.primary,
                dense: true,
                onTap: running ? null : onRun,
              ),
            ),
            if (runError != null) ...[
              const SizedBox(height: 8),
              T(runError!, color: p.alarm, size: kSmall, maxLines: 4),
            ],
            if (result != null) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Pill(
                    result.ok ? 'ok' : 'failed',
                    color: result.ok ? p.ok : p.alarm,
                    dot: true,
                  ),
                  Pill('exit ${result.exitCode}', color: result.exitCode == 0 ? p.dim : p.alarm, mono: true),
                  Pill('${result.durationMs}ms', color: p.dim, mono: true),
                  if (result.timedOut) Pill('timed out', color: p.alarm, filled: true),
                ],
              ),
              if (prettyOutput.isNotEmpty) ...[
                const SizedBox(height: 8),
                const Label('output'),
                const SizedBox(height: 4),
                CodeBlock(text: prettyOutput, lang: 'json'),
              ],
              if (result.rawStdout.isNotEmpty) ...[
                const SizedBox(height: 8),
                const Label('rawStdout'),
                const SizedBox(height: 4),
                CodeBlock(text: result.rawStdout),
              ],
              if (result.stderr.isNotEmpty) ...[
                const SizedBox(height: 8),
                Label('stderr', color: p.alarm),
                const SizedBox(height: 4),
                CodeBlock(text: result.stderr),
              ],
            ],
          ],
        ],
      ),
    );
  }
}
