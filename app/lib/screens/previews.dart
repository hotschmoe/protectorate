import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../api/api.g.dart';
import '../derived.dart';
import '../icons.dart';
import '../local.dart';
import '../preview_frame.dart';
import '../scope.dart';
import '../theme.dart';
import '../widgets.dart';

/// Managed previews and discovered listening ports across the hub and fleet nodes.
class PreviewsScreen extends StatefulWidget {
  const PreviewsScreen({super.key, this.selectedPreviewId});

  final String? selectedPreviewId;

  @override
  State<PreviewsScreen> createState() => _PreviewsScreenState();
}

class _PreviewsScreenState extends State<PreviewsScreen> {
  bool _adding = false;
  bool _registerMode = false;
  bool _https = false;
  bool _coop = false;
  bool _app = false;
  bool _busy = false;
  bool _checkingHealth = false;
  bool _caAvailable = false;
  final Map<String, PreviewHealth> _health = {};
  final Set<String> _embeddedApps = {};
  final Set<String> _embeddedRows = {};
  final Map<String, GlobalKey> _appKeys = {};
  final Map<String, GlobalKey> _rowKeys = {};

  final _nameCtl = TextEditingController();
  final _dirCtl = TextEditingController();
  final _urlCtl = TextEditingController();
  final _portCtl = TextEditingController();
  final _noteCtl = TextEditingController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(_refresh(silent: true));
        _scrollToSelected();
      }
    });
  }

  @override
  void didUpdateWidget(PreviewsScreen old) {
    super.didUpdateWidget(old);
    if (old.selectedPreviewId != widget.selectedPreviewId && widget.selectedPreviewId != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _scrollToSelected();
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final validIds = {for (final p in AppScope.of(context).state.previews) p.id};
    _pruneStale(validIds);
  }

  void _pruneStale(Set<String> validIds) {
    _health.removeWhere((id, _) => !validIds.contains(id));
    _embeddedApps.removeWhere((id) => !validIds.contains(id));
    _embeddedRows.removeWhere((id) => !validIds.contains(id));
    _appKeys.removeWhere((id, _) => !validIds.contains(id));
    _rowKeys.removeWhere((id, _) => !validIds.contains(id));
  }

  void _scrollToSelected() {
    final id = widget.selectedPreviewId;
    if (id == null) return;
    final key = _appKeys[id] ?? _rowKeys[id];
    final ctx = key?.currentContext;
    if (ctx != null) {
      unawaited(Scrollable.ensureVisible(
        ctx,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
        alignment: 0.2,
      ));
    }
  }

  @override
  void dispose() {
    _nameCtl.dispose();
    _dirCtl.dispose();
    _urlCtl.dispose();
    _portCtl.dispose();
    _noteCtl.dispose();
    super.dispose();
  }

  Future<void> _refresh({bool silent = false}) async {
    final app = AppScope.of(context);
    try {
      final res = await app.hub.refreshPreviews();
      if (mounted) {
        setState(() => _caAvailable = res.caCertAvailable);
        if (!silent) app.say('Refreshed previews');
      }
    } catch (e) {
      if (!silent && mounted) app.say('$e', level: Level.alarm);
    }
  }

  Future<void> _checkHealth() async {
    if (_checkingHealth) return;
    final app = AppScope.of(context);
    setState(() => _checkingHealth = true);
    try {
      final res = await app.hub.checkPreviews();
      if (!mounted) return;
      final previews = AppScope.of(context).state.previews;
      final validIds = {for (final x in previews) x.id};
      final next = <String, PreviewHealth>{};
      var ok = 0;
      for (final h in res.checks) {
        final match = previews.where((x) => x.name == h.name && x.url == h.url).firstOrNull;
        if (match != null) {
          next[match.id] = h;
        }
        if (h.alive) ok++;
      }
      setState(() {
        _pruneStale(validIds);
        _health
          ..clear()
          ..addAll(next);
      });
      app.say('Checked ${res.checks.length} preview(s): $ok alive');
    } catch (e) {
      if (mounted) app.say('$e', level: Level.alarm);
    } finally {
      if (mounted) setState(() => _checkingHealth = false);
    }
  }

  Future<void> _submit() async {
    final app = AppScope.of(context);
    final name = _nameCtl.text.trim();
    if (name.isEmpty) {
      app.say('Name is required', level: Level.warn);
      return;
    }
    setState(() => _busy = true);
    try {
      if (_registerMode) {
        final url = _urlCtl.text.trim();
        if (url.isEmpty) {
          app.say('URL is required', level: Level.warn);
          return;
        }
        await app.act(() async {
          await app.hub.registerPreview(RegisterPreviewRequest(
            name: name,
            url: url,
            app: _app,
            note: _noteCtl.text.trim(),
          ));
          if (!mounted) return;
          _resetForm();
        }, done: 'Registered preview $name');
      } else {
        final dir = _dirCtl.text.trim();
        if (dir.isEmpty) {
          app.say('Directory path is required', level: Level.warn);
          return;
        }
        final portTxt = _portCtl.text.trim();
        final port = portTxt.isEmpty ? null : int.tryParse(portTxt);
        if (portTxt.isNotEmpty && port == null) {
          app.say('Port must be a number', level: Level.warn);
          return;
        }
        await app.act(() async {
          await app.hub.startPreview(StartPreviewRequest(
            name: name,
            dir: dir,
            port: port,
            https: _https,
            coop: _coop,
            app: _app,
            note: _noteCtl.text.trim(),
          ));
          if (!mounted) return;
          _resetForm();
        }, done: 'Started preview $name');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _resetForm() {
    if (!mounted) return;
    _nameCtl.clear();
    _dirCtl.clear();
    _urlCtl.clear();
    _portCtl.clear();
    _noteCtl.clear();
    setState(() {
      _adding = false;
      _https = false;
      _coop = false;
      _app = false;
    });
  }

  static String _sanitizeName(String raw) {
    final clean = raw
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9._-]+'), '-')
        .replaceAll(RegExp(r'-{2,}'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    return clean.isEmpty ? 'port' : clean;
  }

  Future<void> _pinDiscovered(DiscoveredPort d) async {
    final app = AppScope.of(context);
    final node = _sanitizeName(d.nodeName.isNotEmpty ? d.nodeName : 'hub');
    final proc = _sanitizeName(d.process.isNotEmpty ? d.process : 'port');
    final suffix = '-${d.port}';
    final prefix = '$node-$proc';
    final maxPrefix = 64 - suffix.length;
    final trimmedPrefix = prefix.length > maxPrefix ? prefix.substring(0, maxPrefix) : prefix;
    final name = '${_sanitizeName(trimmedPrefix)}$suffix';
    await app.act(() async {
      await app.hub.registerPreview(RegisterPreviewRequest(
        name: name,
        url: d.url,
        host: d.host,
        port: d.port,
        https: d.url.startsWith('https://'),
        nodeId: d.nodeId,
        note: 'Pinned from ${d.nodeName}',
      ));
    }, done: 'Pinned $name');
  }

  String _caDownloadUrl(AppScope app) {
    final base = app.hubUrl.isNotEmpty ? app.hubUrl : (pageOrigin() ?? '');
    if (base.isEmpty) return '';
    final clean = base.endsWith('/') ? base.substring(0, base.length - 1) : base;
    return '$clean/api/preview-ca.crt';
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = pal(context);
    final previews = app.state.previews;
    final pinnedApps = previews.where((x) => x.app).toList();
    final discovered = app.state.discoveredPorts;
    final caUrl = _caDownloadUrl(app);

    return ListView(
      padding: const EdgeInsets.symmetric(vertical: 16),
      children: [
        Row(
          children: [
            Buttons([
              Btn(
                _adding ? 'Close form' : 'New preview',
                kind: _adding ? BtnKind.ghost : BtnKind.primary,
                glyph: Glyph.previews,
                onTap: () => setState(() => _adding = !_adding),
              ),
              Btn(
                'Refresh',
                onTap: () => unawaited(_refresh()),
              ),
              Btn(
                _checkingHealth ? 'Checking...' : 'Check health',
                onTap: _checkingHealth ? null : () => unawaited(_checkHealth()),
              ),
              if (_caAvailable && caUrl.isNotEmpty)
                Btn(
                  'Download local HTTPS CA',
                  glyph: Glyph.download,
                  onTap: () => unawaited(app.act(() => openUrl(caUrl))),
                ),
            ]),
          ],
        ),
        if (_adding) ...[
          const SizedBox(height: 12),
          Panel(
            title: _registerMode ? 'Register external preview URL' : 'Start hub-managed static preview',
            trailing: Buttons([
              Btn(
                'Static dir',
                dense: true,
                active: !_registerMode,
                onTap: () => setState(() => _registerMode = false),
              ),
              Btn(
                'External URL',
                dense: true,
                active: _registerMode,
                onTap: () => setState(() => _registerMode = true),
              ),
            ]),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Label('Name'),
                const SizedBox(height: 4),
                Field(controller: _nameCtl, hint: 'sandsim, dustline, ...', enabled: !_busy),
                const SizedBox(height: 10),
                if (_registerMode) ...[
                  const Label('URL'),
                  const SizedBox(height: 4),
                  Field(controller: _urlCtl, hint: 'https://192.168.10.41:8443/', mono: true, enabled: !_busy),
                  const SizedBox(height: 10),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Btn(
                      'App (pinned)',
                      dense: true,
                      active: _app,
                      tooltip: 'Pin this preview to the Pinned Apps panel and sidebar',
                      onTap: _busy ? null : () => setState(() => _app = !_app),
                    ),
                  ),
                ] else ...[
                  const Label('Directory path on hub'),
                  const SizedBox(height: 4),
                  Field(controller: _dirCtl, hint: '/home/user/github/project/dist', mono: true, enabled: !_busy),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Label('Port (optional, auto-allocated)'),
                            const SizedBox(height: 4),
                            Field(controller: _portCtl, hint: 'auto (8100-8199)', mono: true, enabled: !_busy),
                          ],
                        ),
                      ),
                      const SizedBox(width: 12),
                      Padding(
                        padding: const EdgeInsets.only(top: 18),
                        child: Buttons([
                          Btn(
                            'HTTPS',
                            dense: true,
                            active: _https,
                            onTap: _busy ? null : () => setState(() => _https = !_https),
                          ),
                          Btn(
                            'COOP/COEP',
                            dense: true,
                            active: _coop,
                            onTap: _busy ? null : () => setState(() => _coop = !_coop),
                          ),
                          Btn(
                            'App (pinned)',
                            dense: true,
                            active: _app,
                            tooltip: 'Pin this preview to the Pinned Apps panel and sidebar',
                            onTap: _busy ? null : () => setState(() => _app = !_app),
                          ),
                        ]),
                      ),
                    ],
                  ),
                ],
                const SizedBox(height: 10),
                const Label('Note (optional)'),
                const SizedBox(height: 4),
                Field(controller: _noteCtl, hint: 'WebGPU viewer, branch note...', enabled: !_busy),
                const SizedBox(height: 12),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Btn(
                    _busy ? 'Working...' : (_registerMode ? 'Register preview' : 'Start preview'),
                    kind: BtnKind.primary,
                    onTap: _busy ? null : () => unawaited(_submit()),
                  ),
                ),
              ],
            ),
          ),
        ],
        if (pinnedApps.isNotEmpty) ...[
          const SizedBox(height: 14),
          Panel(
            title: 'Pinned apps (${pinnedApps.length})',
            child: Column(
              children: [
                for (var i = 0; i < pinnedApps.length; i++) ...[
                  if (i > 0)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Container(height: 1, color: p.line),
                    ),
                  _PreviewRow(
                    key: _appKeys.putIfAbsent(pinnedApps[i].id, GlobalKey.new),
                    preview: pinnedApps[i],
                    health: _health[pinnedApps[i].id],
                    selected: pinnedApps[i].id == widget.selectedPreviewId,
                    embedded: _embeddedApps.contains(pinnedApps[i].id),
                    onToggleEmbed: () => setState(() {
                      final id = pinnedApps[i].id;
                      if (!_embeddedApps.remove(id)) _embeddedApps.add(id);
                    }),
                  ),
                ],
              ],
            ),
          ),
        ],
        const SizedBox(height: 14),
        Panel(
          title: 'Managed & registered previews (${previews.length})',
          child: previews.isEmpty
              ? T(
                  'No managed previews yet. Sleeves can start one with `protectorate preview start <name> --dir <dir> [--https] [--coop]`.',
                  color: p.dim,
                  maxLines: 3,
                )
              : Column(
                  children: [
                    for (var i = 0; i < previews.length; i++) ...[
                      if (i > 0) Padding(padding: const EdgeInsets.symmetric(vertical: 10), child: Container(height: 1, color: p.line)),
                      _PreviewRow(
                        key: _rowKeys.putIfAbsent(previews[i].id, GlobalKey.new),
                        preview: previews[i],
                        health: _health[previews[i].id],
                        selected: previews[i].id == widget.selectedPreviewId,
                        embedded: _embeddedRows.contains(previews[i].id),
                        onToggleEmbed: () => setState(() {
                          final id = previews[i].id;
                          if (!_embeddedRows.remove(id)) _embeddedRows.add(id);
                        }),
                      ),
                    ],
                  ],
                ),
        ),
        const SizedBox(height: 14),
        Panel(
          title: 'Discovered listening ports (${discovered.length})',
          child: discovered.isEmpty
              ? T(
                  'No unmanaged LAN listening ports detected on the hub or online nodes.',
                  color: p.dim,
                  maxLines: 2,
                )
              : Column(
                  children: [
                    for (var i = 0; i < discovered.length; i++) ...[
                      if (i > 0) Padding(padding: const EdgeInsets.symmetric(vertical: 8), child: Container(height: 1, color: p.line)),
                      _DiscoveredRow(
                        port: discovered[i],
                        onPin: () => unawaited(_pinDiscovered(discovered[i])),
                      ),
                    ],
                  ],
                ),
        ),
      ],
    );
  }
}

class _PreviewRow extends StatelessWidget {
  const _PreviewRow({
    super.key,
    required this.preview,
    this.health,
    this.selected = false,
    required this.embedded,
    required this.onToggleEmbed,
  });

  final Preview preview;
  final PreviewHealth? health;
  final bool selected;
  final bool embedded;
  final VoidCallback onToggleEmbed;

  Widget? _healthBadge(Palette p) {
    final h = health;
    if (h == null) return null;
    if (!h.alive) {
      final status = h.httpStatus == null ? 'down' : 'HTTP ${h.httpStatus}';
      return Pill(status, color: p.alarm);
    }
    final status = h.httpStatus == null ? 'alive' : 'HTTP ${h.httpStatus}';
    final color = (h.httpStatus != null && h.httpStatus! >= 400) ? p.warn : p.ok;
    return Pill('$status · ${h.latencyMs}ms', color: color);
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = pal(context);
    final sleeve = preview.sleeveId == null ? null : app.state.sleeve(preview.sleeveId!);
    final badge = _healthBadge(p);
    final alive = health?.alive ?? preview.alive;
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 5),
              child: Dot(alive ? p.ok : p.alarm, size: 8),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      T(preview.name, weight: FontWeight.w600),
                      if (preview.app) Pill('app', color: p.accent),
                      Pill(preview.kind.wire, color: p.dim),
                      if (preview.https) Pill('HTTPS', color: p.ok),
                      if (preview.coop) Pill('COOP', color: p.info),
                      if (badge != null)
                        badge
                      else if (!preview.alive)
                        Pill('down', color: p.alarm),
                      if (sleeve != null)
                        GestureDetector(
                          onTap: () => app.openSleeve(sleeve.id),
                          child: Pill('sleeve: ${sleeve.name}', color: p.info),
                        ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      onTap: () => unawaited(app.act(() => openUrl(preview.url))),
                      child: T(
                        preview.url,
                        mono: true,
                        size: kSmall,
                        color: p.info,
                      ),
                    ),
                  ),
                  if (health?.err != null && health!.err!.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    T(health!.err!, size: kSmall, color: p.alarm, maxLines: 2),
                  ],
                  if (preview.dir != null && preview.dir!.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    T(preview.dir!, mono: true, size: kSmall, color: p.faint),
                  ],
                  if (preview.note.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    T(preview.note, size: kSmall, color: p.dim, maxLines: 2),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 10),
            Buttons([
              Btn(
                embedded ? 'Hide' : 'Embed',
                dense: true,
                active: embedded,
                onTap: onToggleEmbed,
              ),
              Btn(
                'Open',
                dense: true,
                kind: BtnKind.primary,
                glyph: Glyph.external,
                onTap: () => unawaited(app.act(() => openUrl(preview.url))),
              ),
              IconBtn(
                Glyph.copy,
                tooltip: 'Copy URL',
                onTap: () {
                  unawaited(Clipboard.setData(ClipboardData(text: preview.url)));
                  app.say('Copied ${preview.url}');
                },
              ),
              Btn(
                preview.kind == PreviewKind.external ? 'Remove' : 'Stop',
                dense: true,
                kind: BtnKind.danger,
                glyph: Glyph.close,
                onTap: () => unawaited(app.act(
                  () => app.hub.stopPreview(preview.id),
                  done: 'Stopped ${preview.name}',
                )),
              ),
            ]),
          ],
        ),
        if (embedded) ...[
          const SizedBox(height: 10),
          PreviewFrame(url: preview.url, csp: preview.csp),
        ],
      ],
    );
    if (!selected) return content;
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: p.tint(p.accent, 0.08),
        borderRadius: BorderRadius.circular(kRadius),
        border: Border.all(color: p.accent.withValues(alpha: 0.65)),
      ),
      child: content,
    );
  }
}

class _DiscoveredRow extends StatelessWidget {
  const _DiscoveredRow({required this.port, required this.onPin});

  final DiscoveredPort port;
  final VoidCallback onPin;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = pal(context);
    return Row(
      children: [
        Dot(p.warn, size: 7),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 6,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  T('${port.nodeName}:${port.port}', weight: FontWeight.w500, mono: true),
                  if (port.process.isNotEmpty) Pill(port.process, color: p.dim),
                  Pill('unmanaged', color: p.warn),
                ],
              ),
              const SizedBox(height: 2),
              MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  onTap: () => unawaited(app.act(() => openUrl(port.url))),
                  child: T(port.url, mono: true, size: kSmall, color: p.info),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 10),
        Buttons([
          Btn(
            'Open',
            dense: true,
            glyph: Glyph.external,
            onTap: () => unawaited(app.act(() => openUrl(port.url))),
          ),
          IconBtn(
            Glyph.copy,
            tooltip: 'Copy URL',
            onTap: () {
              unawaited(Clipboard.setData(ClipboardData(text: port.url)));
              app.say('Copied ${port.url}');
            },
          ),
          Btn(
            'Pin',
            dense: true,
            onTap: onPin,
          ),
        ]),
      ],
    );
  }
}
