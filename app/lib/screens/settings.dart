import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../api/api.g.dart';
import '../hub.dart';
import '../icons.dart';
import '../local.dart';
import '../scope.dart';
import '../theme.dart';
import '../widgets.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final _url = TextEditingController();
  final _token = TextEditingController();
  final _code = TextEditingController();
  final _deviceName = TextEditingController();
  bool _initializedFields = false;
  String? _syncedUrl;
  String? _syncedToken;

  List<Device>? _devices;
  String? _loadedFor;
  String? _devicesError;
  bool _addingDevice = false;
  String? _addDeviceError;
  PairingCode? _generatedCode;

  DoctorReport? _doctor;
  String? _doctorError;
  bool _doctorLoading = false;

  bool _pruning = false;
  HubPruneResult? _pruneResult;
  String? _pruneError;

  bool _confirmRebuild = false;
  bool _rebuilding = false;
  RebuildHistoryResult? _rebuildResult;
  String? _rebuildError;

  bool get _maintenanceBusy => _pruning || _rebuilding;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final app = AppScope.of(context);
    if (!_initializedFields || app.hubUrl != _syncedUrl || app.hubToken != _syncedToken) {
      _initializedFields = true;
      _syncedUrl = app.hubUrl;
      _syncedToken = app.hubToken;
      _url.text = app.hubUrl;
      _token.text = app.hubToken;
    }
    _syncHubData(app);
  }

  @override
  void dispose() {
    _url.dispose();
    _token.dispose();
    _code.dispose();
    _deviceName.dispose();
    super.dispose();
  }

  HubApi _api(AppScope app) => HubApi(
    Uri.parse(app.hubUrl),
    token: app.hubToken.isEmpty ? null : app.hubToken,
  );

  void _syncHubData(AppScope app) {
    if (app.hubUrl.isEmpty || app.hubToken.isEmpty) {
      _loadedFor = null;
      _devices = null;
      _devicesError = null;
      _doctor = null;
      _doctorError = null;
      _doctorLoading = false;
      _generatedCode = null;
      _addDeviceError = null;
      return;
    }
    final key = '${app.hubUrl} ${app.hubToken}';
    if (_loadedFor == key) return;
    _loadedFor = key;
    _devicesError = null;
    _doctorError = null;
    _doctorLoading = true;
    _generatedCode = null;
    _addDeviceError = null;
    unawaited(_fetchDevices(app, key));
    unawaited(_fetchDoctor(app, key, refresh: false));
  }

  Future<void> _fetchDevices(AppScope app, String key) async {
    try {
      final l = await _api(app).listDevices();
      if (mounted && _loadedFor == key) {
        setState(() {
          _devices = l.devices;
          _devicesError = null;
        });
      }
    } catch (e) {
      if (mounted && _loadedFor == key) {
        setState(() {
          _devices = null;
          _devicesError = e is StateError ? e.message : '$e';
        });
      }
    }
  }

  Future<void> _fetchDoctor(AppScope app, String key, {required bool refresh}) async {
    try {
      final d = await _api(app).getDoctor(GetDoctorRequest(refresh: refresh));
      if (mounted && _loadedFor == key) {
        setState(() {
          _doctor = d;
          _doctorError = null;
          _doctorLoading = false;
        });
      }
    } catch (e) {
      if (mounted && _loadedFor == key) {
        setState(() {
          _doctorError = e is StateError ? e.message : '$e';
          _doctorLoading = false;
        });
      }
    }
  }

  Future<void> _refreshDoctor(AppScope app) async {
    if (app.hubUrl.isEmpty || app.hubToken.isEmpty || _doctorLoading) return;
    final key = '${app.hubUrl} ${app.hubToken}';
    setState(() {
      _doctorLoading = true;
      _doctorError = null;
    });
    await _fetchDoctor(app, key, refresh: true);
  }

  Future<void> _pruneHub(AppScope app, {required bool dryRun}) async {
    if (_maintenanceBusy) return;
    setState(() {
      _pruning = true;
      _pruneResult = null;
      _pruneError = null;
    });
    try {
      final res = await app.hub.hubPrune(dryRun: dryRun);
      if (mounted) {
        setState(() {
          _pruneResult = res;
          _pruning = false;
        });
        app.say(dryRun
            ? 'Prune preview: ${bytes(res.totalFreedBytes)} reclaimable'
            : 'Pruned ${bytes(res.totalFreedBytes)} (${res.historySegmentsMerged} history merged)');
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _pruneError = e is StateError ? e.message : '$e';
          _pruning = false;
        });
      }
    }
  }

  Future<void> _rebuildHistory(AppScope app) async {
    if (_maintenanceBusy) return;
    setState(() {
      _confirmRebuild = false;
      _rebuilding = true;
      _rebuildResult = null;
      _rebuildError = null;
    });
    try {
      final res = await app.hub.rebuildHistory();
      if (!mounted) return;
      setState(() {
        _rebuildResult = res;
        _rebuilding = false;
      });
      app.say(
        'Rebuilt history: ${res.removedSegments} removed, ${res.newSegments} new, '
        '${res.indexedDocs} docs indexed (${bytes(res.bytesFreed)} freed)',
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _rebuildError = e is StateError ? e.message : '$e';
        _rebuilding = false;
      });
    }
  }

  Future<void> _addDevice(AppScope app) async {
    if (_addingDevice) return;
    final name = _deviceName.text.trim();
    if (name.isEmpty) {
      setState(() => _addDeviceError = 'Device name is required');
      return;
    }
    setState(() {
      _addingDevice = true;
      _addDeviceError = null;
    });
    try {
      final pc = await _api(app).addDevice(AddDeviceRequest(name: name));
      if (mounted) {
        _deviceName.clear();
        setState(() {
          _addingDevice = false;
          _generatedCode = pc;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _addingDevice = false;
          _addDeviceError = e is StateError ? e.message : '$e';
        });
      }
    }
  }

  /// The hub machine's doctor report, read-only: one line per harness, then the problems.
  Widget _doctorPanel(AppScope app, Palette p) {
    final d = _doctor;
    final checked = d == null
        ? null
        : (d.checkedAt.millisecondsSinceEpoch == 0
              ? 'not yet'
              : '${d.checkedAt.toLocal().toIso8601String().substring(0, 10)} ${hhmm(d.checkedAt.toLocal())}');
    return Panel(
      title: 'Doctor',
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (checked != null) ...[
            T('checked $checked', color: p.faint, size: kSmall),
            const SizedBox(width: 10),
          ],
          Btn(
            _doctorLoading ? 'Checking...' : 'Refresh',
            dense: true,
            onTap: _doctorLoading ? null : () => unawaited(_refreshDoctor(app)),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_doctorError != null) ...[
            T('Doctor failed: $_doctorError', color: p.alarm, maxLines: 3),
            if (d != null) const SizedBox(height: 10),
          ],
          if (d == null && _doctorError == null)
            T('Checking hub readiness...', color: p.faint),
          if (d != null) ...[
            KV('System', Wrap(spacing: 8, runSpacing: 6, children: [
              Pill('${d.os}/${d.arch}', color: p.dim, mono: true),
              Pill(d.sandboxOk ? 'sandbox ok' : 'sandbox not ok', color: d.sandboxOk ? p.ok : p.alarm, dot: true),
              Pill(d.ghLoggedIn ? 'gh ${d.ghAccount}' : 'gh not logged in',
                  color: d.ghLoggedIn ? p.ok : p.warn, dot: true),
            ])),
            for (final h in d.harnesses)
              KV(h.name, Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  Pill(h.eligible ? 'ready' : 'not ready', color: h.eligible ? p.ok : p.warn, dot: true),
                  const SizedBox(width: 8),
                  Flexible(child: T(h.present ? '${h.version} (${h.install})' : 'missing',
                      mono: true, size: 12, color: p.dim)),
                ]),
                if (!h.eligible && h.reasons.isNotEmpty)
                  Padding(padding: const EdgeInsets.only(top: 3),
                      child: T(h.reasons.join('; '), color: p.warn, size: kSmall, maxLines: 3)),
                if (h.updateNote.isNotEmpty)
                  Padding(padding: const EdgeInsets.only(top: 3),
                      child: T('Last update: ${h.updateNote}', color: p.faint, size: kSmall, maxLines: 2)),
              ])),
            for (final sd in d.sleeveDevices) KV('Device', T(sd, mono: true, size: 12, color: p.dim)),
            for (final x in d.problems) KV('Problem', T(x, color: p.warn, maxLines: 3)),
            const SizedBox(height: 4),
            Line([
              sp(context, 'Use Refresh above or run ', color: p.faint, size: kSmall),
              sp(context, 'protectorate doctor --refresh', mono: true, color: p.dim, size: 11.5),
              sp(context, ' on the hub.', color: p.faint, size: kSmall),
            ], maxLines: 2),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = pal(context);
    final kept = pageOrigin() != null ? 'kept in this browser' : 'kept on this device';
    void save() {
      app.connect(_url.text, _token.text);
      app.say(_url.text.trim().isEmpty
          ? 'No hub URL: using the scripted fake hub'
          : 'Connecting to ${_url.text.trim()} ($kept)');
    }
    Future<void> pair() async {
      final url = _url.text.trim();
      final code = _code.text;
      await app.act(() async {
        final name = await app.pair(code, url: url.isEmpty ? null : url);
        if (mounted) _code.clear();
        app.say('Paired as $name ($kept)');
      });
    }
    Future<void> revoke(Device d) => app.act(() async {
      await _api(app).revokeDevice(DeviceRef(deviceId: d.id));
      if (d.id == loadSetting('device_id')) {
        app.connect(app.hubUrl, '');
      } else if (mounted) {
        final key = '${app.hubUrl} ${app.hubToken}';
        await _fetchDevices(app, key);
      }
    }, done: 'Revoked ${d.name}');
    final me = loadSetting('device_id');
    final connected = app.connected;
    final hasAuthHub = app.hubUrl.isNotEmpty && app.hubToken.isNotEmpty;
    const gap = SizedBox(height: 16);
    return Align(
      alignment: Alignment.topLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: ListView(
          padding: const EdgeInsets.symmetric(vertical: 20),
          children: [
            Panel(
              title: 'Hub',
              trailing: Pill(connected ? 'Connected' : 'Offline', color: connected ? p.ok : p.alarm, dot: true),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  KV('Connected to', T(app.hub.label, mono: true, size: 12.5, maxLines: 2)),
                  KV('Hub', T('${app.state.hub.name}   ${app.state.hub.version}', mono: true, size: 12.5,
                      color: p.dim, maxLines: 2)),
                  if (app.state.hub.inventory != null || app.state.hub.sample != null)
                    KV(
                      'Host',
                      T(
                        [
                          if (app.state.hub.inventory case final inv?)
                            '${inv.cpuCount}c / ${bytes(inv.ramBytes)}',
                          if (app.state.hub.sample?.cpuPct case final cpu?)
                            'CPU ${cpu.toStringAsFixed(1)}%',
                          if (app.state.hub.sample?.load1 case final load?)
                            'load ${load.toStringAsFixed(2)}',
                          if (app.state.hub.sample?.memAvailBytes case final avail?)
                            '${bytes(avail)} free',
                        ].join('  '),
                        mono: true,
                        size: 12,
                        color: p.dim,
                        maxLines: 2,
                      ),
                    ),
                  if (app.state.hub.historyCapped.isNotEmpty)
                    KV(
                      'History',
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          for (final w in app.state.hub.historyCapped)
                            T(w, color: p.warn, size: kSmall, maxLines: 3),
                        ],
                      ),
                    ),
                  if (hasAuthHub)
                    KV(
                      'Maintenance',
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Buttons([
                            Btn(
                              _pruning ? 'Checking...' : 'Prune dry run',
                              dense: true,
                              onTap: _maintenanceBusy ? null : () => unawaited(_pruneHub(app, dryRun: true)),
                            ),
                            Btn(
                              _pruning ? 'Pruning...' : 'Prune',
                              kind: BtnKind.danger,
                              dense: true,
                              onTap: _maintenanceBusy ? null : () => unawaited(_pruneHub(app, dryRun: false)),
                            ),
                            if (_confirmRebuild) ...[
                              Btn(
                                _rebuilding ? 'Rebuilding...' : 'Confirm rebuild',
                                kind: BtnKind.danger,
                                dense: true,
                                onTap: _maintenanceBusy ? null : () => unawaited(_rebuildHistory(app)),
                              ),
                              Btn(
                                'Cancel',
                                kind: BtnKind.ghost,
                                dense: true,
                                onTap: _maintenanceBusy ? null : () => setState(() => _confirmRebuild = false),
                              ),
                            ] else
                              Btn(
                                _rebuilding ? 'Rebuilding...' : 'Rebuild history',
                                dense: true,
                                tooltip: 'Compact and reindex all history segments',
                                onTap: _maintenanceBusy
                                    ? null
                                    : () => setState(() => _confirmRebuild = true),
                              ),
                          ]),
                          if (_pruneError != null)
                            Padding(
                              padding: const EdgeInsets.only(top: 6),
                              child: T(_pruneError!, color: p.alarm, size: kSmall, maxLines: 2),
                            ),
                          if (_pruneResult case final pr?)
                            Padding(
                              padding: const EdgeInsets.only(top: 6),
                              child: T(
                                '${pr.dryRun ? "Would free" : "Freed"} ${bytes(pr.totalFreedBytes)} '
                                '(releases: ${pr.releases.removedCount}, '
                                'clients: ${pr.clients.removedCount}, '
                                'run dirs: ${pr.runDirs.removedCount}, '
                                'history merged: ${pr.historySegmentsMerged})',
                                color: p.dim,
                                size: kSmall,
                                maxLines: 2,
                              ),
                            ),
                          if (_rebuildError != null)
                            Padding(
                              padding: const EdgeInsets.only(top: 6),
                              child: T(_rebuildError!, color: p.alarm, size: kSmall, maxLines: 2),
                            ),
                          if (_rebuildResult case final rr?)
                            Padding(
                              padding: const EdgeInsets.only(top: 6),
                              child: T(
                                'History rebuilt: ${rr.removedSegments} removed, '
                                '${rr.newSegments} new, ${rr.indexedDocs} docs indexed '
                                '(${bytes(rr.bytesFreed)} freed)',
                                color: p.dim,
                                size: kSmall,
                                maxLines: 2,
                              ),
                            ),
                        ],
                      ),
                    ),
                  KV('Hub URL', Field(
                    controller: _url,
                    mono: true,
                    hint: 'https://hub.example.lan (empty: scripted fake hub)',
                    onSubmit: (_) => save(),
                  )),
                  KV('Device token', Field(
                    controller: _token,
                    mono: true,
                    hint: 'pd1.xxxxxxxx (set by pairing)',
                    obscure: true,
                    onSubmit: (_) => save(),
                  )),
                  KV('', Align(alignment: Alignment.centerLeft,
                      child: Btn('Save and connect', kind: BtnKind.primary, onTap: save))),
                ],
              ),
            ),
            gap,
            Panel(
              title: 'Pair this device',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  KV('Pairing code', Field(
                    controller: _code,
                    mono: true,
                    hint: 'XXXX-XXXX-XXXX',
                    onSubmit: (_) => unawaited(pair()),
                  )),
                  KV('', Wrap(spacing: 12, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
                    Btn('Pair', onTap: () => unawaited(pair())),
                    Line([
                      sp(context, 'On the hub: ', color: p.faint, size: kSmall),
                      sp(context, 'protectorate device add <name>', mono: true, color: p.dim, size: 11.5),
                    ], maxLines: 2),
                  ])),
                ],
              ),
            ),
            if (hasAuthHub) ...[
              gap,
              Panel(
                title: 'Devices',
                trailing: _devices == null ? null : T('${_devices!.length}', color: p.faint, size: kSmall),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Field(
                            controller: _deviceName,
                            hint: 'New device name (e.g. phone, laptop)',
                            enabled: !_addingDevice,
                            onSubmit: (_) => unawaited(_addDevice(app)),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Btn(
                          _addingDevice ? 'Generating...' : 'Pair code',
                          onTap: _addingDevice ? null : () => unawaited(_addDevice(app)),
                        ),
                      ],
                    ),
                    if (_addDeviceError != null) ...[
                      const SizedBox(height: 8),
                      T(_addDeviceError!, color: p.alarm, size: kSmall, maxLines: 2),
                    ],
                    if (_generatedCode case final pc?) ...[
                      const SizedBox(height: 10),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        decoration: BoxDecoration(
                          color: p.raised,
                          borderRadius: BorderRadius.circular(kRadius),
                          border: Border.all(color: p.accent.withValues(alpha: 0.45)),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  T(
                                    'Pair code for ${pc.name} (expires ${hhmm(pc.expiresAt.toLocal())})',
                                    size: kSmall,
                                    color: p.dim,
                                  ),
                                  const SizedBox(height: 2),
                                  T(pc.code, mono: true, weight: FontWeight.w600, color: p.accent),
                                ],
                              ),
                            ),
                            IconBtn(
                              Glyph.copy,
                              tooltip: 'Copy pairing code',
                              onTap: () {
                                unawaited(Clipboard.setData(ClipboardData(text: pc.code)));
                                app.say('Copied pairing code');
                              },
                            ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 10),
                    if (_devicesError != null)
                      T('Could not load devices: $_devicesError', color: p.alarm, maxLines: 3)
                    else if (_devices == null)
                      T('Loading...', color: p.faint)
                    else
                      for (final d in _devices!)
                        Container(
                          height: 40,
                          decoration: BoxDecoration(border: Border(top: BorderSide(color: p.line))),
                          child: Row(children: [
                            Expanded(child: Line([
                              sp(context, d.name, weight: FontWeight.w500),
                              sp(context, '   ${d.id}', mono: true, color: p.faint, size: 11.5),
                            ])),
                            if (d.id == me) ...[Pill('this device', color: p.accent), const SizedBox(width: 10)],
                            Btn('Revoke', kind: BtnKind.danger, dense: true, onTap: () => unawaited(revoke(d))),
                          ]),
                        ),
                  ],
                ),
              ),
              gap,
              _doctorPanel(app, p),
            ],
            gap,
            Panel(
              title: 'Appearance',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  KV('Theme', Align(alignment: Alignment.centerLeft, child: Buttons([
                    Btn('Dark', active: app.dark, onTap: () => app.setDark(true)),
                    Btn('Light', active: !app.dark, onTap: () => app.setDark(false)),
                  ]))),
                  KV('Fonts', T('Inter for the interface, JetBrains Mono for code (both SIL OFL 1.1, bundled)',
                      color: p.dim, maxLines: 2)),
                  KV('App version', T(kVersion, mono: true, size: 12.5, color: p.dim)),
                ],
              ),
            ),
            gap,
            Panel(
              title: 'Keyboard',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final (k, v) in const [
                    ('F1', 'Envoy'),
                    ('F2', 'Sleeves'),
                    ('F3', 'Approvals'),
                    ('F4', 'Nodes'),
                    ('F5', 'Quota'),
                    ('F6', 'Mail and events'),
                    ('F7', 'Previews'),
                    ('F8', 'Extensions'),
                    ('F12', 'Settings'),
                    ('Esc, Ctrl K', 'Command palette'),
                    ('Enter', 'Send; Shift+Enter breaks the line'),
                  ])
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Row(children: [
                        SizedBox(width: 120, child: Align(alignment: Alignment.centerLeft,
                            child: Wrap(spacing: 4, children: [for (final x in k.split(', ')) Kbd(x)]))),
                        Expanded(child: T(v, color: p.dim)),
                      ]),
                    ),
                ],
              ),
            ),
            gap,
            Panel(
              title: 'Commands',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final (k, v) in commandHelp)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        SizedBox(width: 140, child: T(k, mono: true, size: 12, color: p.accent)),
                        Expanded(child: T(v, color: p.dim, maxLines: 2)),
                      ]),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

const commandHelp = [
  ('e', 'Envoy chat'),
  ('s [name]', 'Sleeves, or open one sleeve'),
  ('n [name]', 'Nodes, or open one node'),
  ('a', 'Approvals'),
  ('p', 'Previews and ports'),
  ('ext', 'Extensions'),
  ('q', 'Quota'),
  ('ev', 'Mail and events'),
  ('> text', 'Send text to Envoy'),
  ('/approve [id]', 'Approve; without an id, the only pending one'),
  ('/deny [id]', 'Deny; same rule'),
  ('/interrupt', 'Interrupt the open sleeve'),
  ('/stop', 'Stop the open sleeve and its children'),
  ('/resleeve <harness> [model] [effort]', 'Resleeve the open sleeve'),
  ('theme', 'Switch between dark and light'),
  ('set', 'Settings'),
];
