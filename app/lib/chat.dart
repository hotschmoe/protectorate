import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'api/api.g.dart';
import 'derived.dart';
import 'hub.dart';
import 'icons.dart';
import 'local.dart';
import 'model_selection.dart';
import 'scope.dart';
import 'terminal_vt.dart';
import 'theme.dart';
import 'widgets.dart';

/// The transcript and composer stay readable on wide windows.
const double _readable = 920;

Widget _column(Widget child) => Align(
  alignment: Alignment.topLeft,
  child: ConstrainedBox(
    constraints: const BoxConstraints(maxWidth: _readable),
    child: SizedBox(width: double.infinity, child: child),
  ),
);

/// A sleeve's chat: header with status and actions, stats, transcript and composer. Envoy uses the
/// same view; it is a root sleeve like any other.
class SleeveView extends StatefulWidget {
  const SleeveView({super.key, required this.sleeveId, this.envoy = false});

  final String sleeveId;
  final bool envoy;

  @override
  State<SleeveView> createState() => _SleeveViewState();
}

enum _Pending { none, resleeve, stop }

enum _SendMode { queue, steer, supersede }

class _SleeveViewState extends State<SleeveView> {
  final _text = TextEditingController();
  final _focus = FocusNode();
  DraftStore? _drafts;
  DraftStore? _fallbackDrafts;
  bool _syncingDraft = false;
  _Pending _pending = _Pending.none;
  _SendMode _sendMode = _SendMode.queue;
  Harness? _resleeveTarget;
  ModelSelection _selection = defaultModelSelection;
  bool _takeover = false;
  bool _diffOpen = false;
  int _detailLevel = 2;
  bool _childrenExpanded = false;

  DraftStore _activeDrafts() => _drafts ?? (_fallbackDrafts ??= DraftStore());

  @override
  void initState() {
    super.initState();
    final saved = int.tryParse(loadSetting('detail_level') ?? '');
    if (saved != null) _detailLevel = saved.clamp(1, 4);
    _focus.addListener(() {
      if (mounted) setState(() {});
    });
    _text.addListener(_onComposerChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next = AppScope.of(context).drafts ?? _activeDrafts();
    if (_drafts != next) {
      _drafts?.removeListener(_onDraftStoreChanged);
      _drafts = next;
      _drafts!.addListener(_onDraftStoreChanged);
    }
    _syncControllerFromStore();
  }

  @override
  void didUpdateWidget(SleeveView old) {
    super.didUpdateWidget(old);
    if (old.sleeveId != widget.sleeveId) {
      _pending = _Pending.none;
      _sendMode = _SendMode.queue;
      _takeover = false;
      _diffOpen = false;
      _childrenExpanded = false;
      _syncControllerFromStore();
    }
  }

  void _onComposerChanged() {
    if (_syncingDraft) return;
    _activeDrafts().setText(widget.sleeveId, _text.text);
  }

  void _onDraftStoreChanged() {
    if (!mounted) return;
    _syncControllerFromStore();
    setState(() {});
  }

  void _syncControllerFromStore() {
    final desired = _activeDrafts().entryFor(widget.sleeveId).text;
    if (_text.text == desired) return;
    _syncingDraft = true;
    try {
      _text.value = TextEditingValue(
        text: desired,
        selection: TextSelection.collapsed(offset: desired.length),
      );
    } finally {
      _syncingDraft = false;
    }
  }

  void _setDetailLevel(int level) {
    final next = level.clamp(1, 4);
    if (next == _detailLevel) return;
    setState(() => _detailLevel = next);
    saveSetting('detail_level', '$next');
  }

  Future<void> _interrupt(AppScope app, Sleeve s) async {
    final drafts = _activeDrafts();
    final sleeveId = s.id;
    if (!drafts.beginOp(sleeveId)) {
      app.say('Another operation is in progress for ${s.name}', level: Level.warn);
      return;
    }
    try {
      final withdrawn = await app.hub.interrupt(sleeveId, withdrawQueued: true);
      if (withdrawn.isNotEmpty) {
        drafts.restoreWithdrawn(sleeveId, withdrawn);
        app.say('Restored ${withdrawn.length} queued message(s) to draft');
      }
    } catch (e) {
      app.say(e is StateError ? e.message : '$e', level: Level.alarm);
    } finally {
      drafts.endOp(sleeveId);
    }
  }

  @override
  void dispose() {
    _drafts?.removeListener(_onDraftStoreChanged);
    _fallbackDrafts?.dispose();
    _text.removeListener(_onComposerChanged);
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  bool _canSteer(Sleeve s) {
    if (s.lifecycle != Lifecycle.running) return false;
    final h = s.incarnation?.harness;
    return h == Harness.codex || h == Harness.piVendor || h == Harness.piLocal;
  }

  _SendMode _effectiveSendMode(Sleeve s) {
    if (s.lifecycle != Lifecycle.running) return _SendMode.queue;
    if (_sendMode == _SendMode.steer && !_canSteer(s)) return _SendMode.queue;
    return _sendMode;
  }

  Future<void> _send(AppScope app, Sleeve s) async {
    if (s.lifecycle != Lifecycle.running) return;
    final drafts = _activeDrafts();
    final sleeveId = s.id;
    final entry = drafts.entryFor(sleeveId);
    final t = entry.text.trim();
    if (t.isEmpty) return;
    final capturedRev = entry.revision;
    if (!drafts.beginOp(sleeveId)) return;
    final mode = _effectiveSendMode(s);
    final delivery = mode == _SendMode.steer ? Delivery.steer : Delivery.queue;
    final supersede = mode == _SendMode.supersede;
    try {
      await app.hub.send(
        sleeveId,
        t,
        delivery: delivery,
        supersede: supersede,
      );
      drafts.clearIfUnchanged(sleeveId, capturedRev);
      if (mounted && widget.sleeveId == sleeveId && _sendMode == _SendMode.supersede) {
        _sendMode = _SendMode.queue;
      }
    } catch (e) {
      app.say(e is StateError ? e.message : '$e', level: Level.alarm);
    } finally {
      drafts.endOp(sleeveId);
      if (mounted && widget.sleeveId == sleeveId) {
        _focus.requestFocus();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = pal(context);
    final phone = Look.of(context).phone;
    final s = app.state.sleeve(widget.sleeveId);
    if (s == null) return EmptyState('No sleeve ${widget.sleeveId}', glyph: Glyph.sleeves);
    if (_takeover) {
      return _TerminalView(
        key: ValueKey('term-${s.id}'),
        sleeve: s,
        onBack: () => setState(() => _takeover = false),
      );
    }
    return LayoutBuilder(builder: (context, box) {
      final wideDiff = box.maxWidth >= 1040;
      final running = s.lifecycle == Lifecycle.running;
      final canStart = s.lifecycle == Lifecycle.stopped || s.lifecycle == Lifecycle.parked;
      final busy = _activeDrafts().entryFor(s.id).busy;
      void onDiffTap() {
        if (wideDiff) {
          setState(() => _diffOpen = !_diffOpen);
        } else {
          unawaited(showModalBottomSheet<void>(
            context: context,
            isScrollControlled: true,
            backgroundColor: Colors.transparent,
            builder: (sheetCtx) => Look(
              p: p,
              phone: phone,
              child: AppScope(
                hub: app.hub,
                state: app.state,
                connected: app.connected,
                hubError: app.hubError,
                go: app.go,
                openSleeve: app.openSleeve,
                openNode: app.openNode,
                openPreview: app.openPreview,
                say: app.say,
                dark: app.dark,
                setDark: app.setDark,
                hubUrl: app.hubUrl,
                hubToken: app.hubToken,
                connect: app.connect,
                pair: app.pair,
                drafts: app.drafts,
                pendingDenies: app.pendingDenies,
                child: FractionallySizedBox(
                  heightFactor: 0.86,
                  child: Container(
                    decoration: BoxDecoration(
                      color: p.bg,
                      borderRadius: const BorderRadius.vertical(top: Radius.circular(12)),
                      border: Border(top: BorderSide(color: p.edge)),
                    ),
                    child: _SleeveDiffPane(
                      key: ValueKey('diff-sheet-${s.id}'),
                      sleeveId: s.id,
                      sleeveName: s.name,
                      onClose: () => Navigator.of(sheetCtx).pop(),
                    ),
                  ),
                ),
              ),
            ),
          ));
        }
      }
      final actions = <_Action>[
        _Action('Interrupt', Glyph.interrupt, 'Stop the current turn',
            running && !busy ? () => unawaited(_interrupt(app, s)) : null),
        if (canStart)
          _Action('Start', Glyph.power, 'Start this sleeve',
              () => unawaited(app.act(() => app.hub.start(s.id), done: 'Starting ${s.name}')))
        else
          _Action('Stop', Glyph.power, 'Stop this sleeve and its children',
              () => setState(() => _pending = _Pending.stop)),
        _Action('Resleeve', Glyph.resleeve, 'Move this sleeve to another harness',
            () => setState(() {
              _pending = _Pending.resleeve;
              _resleeveTarget = null;
              _selection = defaultModelSelection;
            })),
        _Action('Diff', Glyph.branch, 'Inspect git status and diff', onDiffTap,
            active: wideDiff && _diffOpen),
        _Action('Terminal', Glyph.terminal, 'Take over the harness terminal (advanced)',
            () => setState(() => _takeover = true)),
      ];
      final st = sleeveStatus(p, s);
      final status = Tick(
        builder: (c, now) => StatusPill(st,
            suffix: s.incarnation == null ? null : clock(now.difference(s.incarnation!.activity.since))),
      );
      final header = phone
          ? Container(
              padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
              decoration: BoxDecoration(border: Border(bottom: BorderSide(color: p.line))),
              child: Row(children: [
                Flexible(
                  fit: FlexFit.tight,
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: status,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                for (final a in actions) IconBtn(a.glyph, tooltip: a.label, onTap: a.onTap, size: 34,
                    color: a.active ? p.accent : null),
              ]),
            )
          : Container(
              height: 56,
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Row(children: [
                Expanded(
                  child: Row(children: [
                    Flexible(child: T(widget.envoy ? 'Envoy' : s.name, size: kTitle, weight: FontWeight.w600)),
                    const SizedBox(width: 12),
                    status,
                  ]),
                ),
                for (final a in actions) ...[
                  const SizedBox(width: 4),
                  Btn(a.label, glyph: a.glyph, kind: BtnKind.ghost, tooltip: a.tip,
                      active: a.active, onTap: a.onTap),
                ],
              ]),
            );
      final children = app.state.sleeves.where((c) => c.parentId == s.id).toList();
      final main = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          header,
          Container(
            padding: EdgeInsets.fromLTRB(phone ? 12 : 24, phone ? 8 : 0, phone ? 12 : 24, 10),
            decoration: BoxDecoration(border: Border(bottom: BorderSide(color: p.line))),
            child: _Stats(
              sleeve: s,
              detailLevel: _detailLevel,
              onDetailLevel: _setDetailLevel,
            ),
          ),
          Expanded(
            child: TranscriptView(
              sleeveId: s.id,
              envoy: widget.envoy,
              detailLevel: _detailLevel,
            ),
          ),
          Padding(
            padding: EdgeInsets.fromLTRB(phone ? 8 : 24, 0, phone ? 8 : 24, phone ? 8 : 16),
            child: _column(Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (children.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: _ChildrenBar(
                      children: children,
                      expanded: _childrenExpanded,
                      onToggle: () => setState(() => _childrenExpanded = !_childrenExpanded),
                    ),
                  ),
                if (_pending != _Pending.none)
                  Padding(padding: const EdgeInsets.only(bottom: 8), child: _pendingBar(app, s, p)),
                _composer(app, s, p, running, phone),
              ],
            )),
          ),
        ],
      );
      if (!wideDiff || !_diffOpen) return main;
      return Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: main),
          Container(width: 1, color: p.line),
          SizedBox(
            width: 440,
            child: _SleeveDiffPane(
              key: ValueKey('diff-${s.id}'),
              sleeveId: s.id,
              sleeveName: s.name,
              onClose: () => setState(() => _diffOpen = false),
            ),
          ),
        ],
      );
    });
  }

  Widget _composer(AppScope app, Sleeve s, Palette p, bool running, bool phone) {
    final focused = _focus.hasFocus;
    final canSteer = _canSteer(s);
    final mode = _effectiveSendMode(s);
    final busy = _activeDrafts().entryFor(s.id).busy;
    final canSend = running && !busy;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 8, 8),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: focused ? p.accent.withValues(alpha: 0.7) : p.edge),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Field(
            controller: _text,
            focusNode: _focus,
            bare: true,
            hint: widget.envoy ? 'Message Envoy' : 'Message ${s.name}',
            multiline: true,
            onSubmit: canSend ? (_) => unawaited(_send(app, s)) : null,
          ),
          const SizedBox(height: 6),
          Row(children: [
            Expanded(
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Btn(
                    'Queue',
                    dense: true,
                    active: running && mode == _SendMode.queue,
                    tooltip: 'Queue message for the next turn',
                    onTap: canSend ? () => setState(() => _sendMode = _SendMode.queue) : null,
                  ),
                  Btn(
                    'Steer',
                    dense: true,
                    active: canSteer && mode == _SendMode.steer,
                    tooltip: canSteer
                        ? 'Inject directly into the active turn'
                        : 'Steer requires a running Codex or Pi sleeve',
                    onTap: canSteer && !busy
                        ? () => setState(() => _sendMode = _SendMode.steer)
                        : null,
                  ),
                  Btn(
                    'Supersede',
                    dense: true,
                    active: running && mode == _SendMode.supersede,
                    tooltip: 'Clear queued messages and interrupt the running turn',
                    onTap: canSend ? () => setState(() => _sendMode = _SendMode.supersede) : null,
                  ),
                  if (!phone)
                    T('Enter to send, Shift+Enter for a new line', color: p.faint, size: kSmall),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Btn(
              busy ? 'Busy...' : 'Send',
              glyph: Glyph.send,
              kind: BtnKind.primary,
              dense: true,
              onTap: canSend ? () => unawaited(_send(app, s)) : null,
            ),
          ]),
        ],
      ),
    );
  }

  Widget _pendingBar(AppScope app, Sleeve s, Palette p) {
    switch (_pending) {
      case _Pending.resleeve:
        final order = {
          ...s.resleeveTo.where((h) => h != Harness.unknown),
          Harness.claude, Harness.codex, Harness.grok, Harness.piVendor,
          Harness.piLocal, Harness.antigravity,
        };
        final current = s.incarnation?.harness;
        final target = _resleeveTarget;
        return Panel(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              T('Resleeve ${s.name} to', color: p.dim),
              const SizedBox(height: 6),
              Buttons([
                for (final h in order)
                  Btn(harnessName(h), dense: true, active: h == target,
                      tooltip: h == current ? 'Current harness' : null,
                      onTap: () => setState(() {
                        if (target != h) _selection = defaultModelSelection;
                        _resleeveTarget = h;
                      })),
              ]),
              if (target != null) ...[
                const SizedBox(height: 10),
                ModelSelectionFields(key: ValueKey(target), hub: app.hub, harness: target,
                    onChanged: (value) => _selection = value),
              ],
              const SizedBox(height: 10),
              Buttons([
                Btn('Resleeve', kind: BtnKind.primary, dense: true, onTap: target == null ? null : () {
                  final req = ResleeveRequest(
                    sleeveId: s.id,
                    target: target,
                    model: _selection.model,
                    provider: _selection.provider,
                    effort: _selection.effort,
                  );
                  setState(() => _pending = _Pending.none);
                  unawaited(app.act(() => app.hub.resleeve(req),
                      done: 'Resleeving ${s.name} to ${harnessName(target)}'));
                }),
                Btn('Cancel', kind: BtnKind.ghost, dense: true,
                    onTap: () => setState(() => _pending = _Pending.none)),
              ]),
            ],
          ),
        );
      case _Pending.stop:
        final kids = app.state.sleeves
            .where((c) => c.parentId == s.id && c.lifecycle != Lifecycle.stopped)
            .length;
        return Panel(
          accent: p.alarm,
          padding: const EdgeInsets.all(12),
          child: Buttons([
            T('Stop ${s.name}${kids > 0 ? ' and $kids children' : ''}?', color: p.alarm,
                weight: FontWeight.w500),
            Btn('Stop', kind: BtnKind.danger, glyph: Glyph.power, onTap: () {
              setState(() => _pending = _Pending.none);
              unawaited(app.act(() => app.hub.stop(s.id)));
            }),
            Btn('Cancel', kind: BtnKind.ghost, onTap: () => setState(() => _pending = _Pending.none)),
          ]),
        );
      case _Pending.none:
        return const SizedBox.shrink();
    }
  }
}

class _Action {
  const _Action(this.label, this.glyph, this.tip, this.onTap, {this.active = false});

  final String label;
  final Glyph glyph;
  final String tip;
  final VoidCallback? onTap;
  final bool active;
}

/// The incarnation at a glance: harness and model, generation, turn, context, cache, budget,
/// quota, branch and transcript detail level selector.
class _Stats extends StatelessWidget {
  const _Stats({
    required this.sleeve,
    required this.detailLevel,
    required this.onDetailLevel,
  });

  final Sleeve sleeve;
  final int detailLevel;
  final ValueChanged<int> onDetailLevel;

  @override
  Widget build(BuildContext context) {
    final p = pal(context);
    final app = AppScope.of(context);
    final inc = sleeve.incarnation;
    final parkReason = sleeve.parkReason;
    final warning = sleeve.warning;
    Widget item(String label, Widget value) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [T(label, color: p.faint, size: kSmall), const SizedBox(width: 6), value],
    );
    Widget v(String t, {Color? color, bool mono = false}) =>
        T(t, color: color ?? p.dim, size: kSmall, mono: mono);
    Widget banner(String text, Color color) => Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon16(Glyph.alert, color: color, size: 13),
          ),
          const SizedBox(width: 6),
          Expanded(child: T(text, color: color, size: kSmall, maxLines: 3)),
        ],
      ),
    );
    final Widget stats;
    if (inc == null) {
      stats = Wrap(
        spacing: 20,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          item('No incarnation', v(cap(sleeve.lifecycle.wire))),
          if (sleeve.queued > 0) item('Queued', Pill('${sleeve.queued}', color: p.info)),
          if (sleeve.branch != null) _branch(context, sleeve.branch!),
        ],
      );
    } else {
      final q = app.state.quota(inc.subscription);
      final w = q?.tightest;
      final modelLabel = inc.provider.isNotEmpty && !inc.model.startsWith('${inc.provider}/')
          ? '${inc.provider}/${inc.model.isEmpty ? '-' : inc.model}'
          : (inc.model.isEmpty ? '-' : inc.model);
      stats = Tick(
        builder: (c, now) => Wrap(
          spacing: 20,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Row(mainAxisSize: MainAxisSize.min, children: [
              Pill(harnessName(inc.harness), color: p.accent),
              const SizedBox(width: 8),
              v(modelLabel, mono: true, color: p.fg),
              if (inc.effort != null && inc.effort!.isNotEmpty) ...[
                const SizedBox(width: 6),
                Pill(inc.effort!, color: p.dim),
              ],
            ]),
            item('Gen', v('${inc.g}  ${inc.mode.wire}')),
            item('Turn', v('${inc.turn}')),
            item('Context', Row(mainAxisSize: MainAxisSize.min, children: [
              Meter(inc.contextFraction, width: 64, pct: false, warnAt: 0.75, alarmAt: 0.9),
              const SizedBox(width: 6),
              v(tokens(inc.contextTokens)),
            ])),
            if (inc.cacheRatio != null) item('Cache', v('${(inc.cacheRatio! * 100).round()}%')),
            if (sleeve.queued > 0) item('Queued', Pill('${sleeve.queued}', color: p.info)),
            if (sleeve.budgetLimit != null)
              item('Budget', Meter((sleeve.budgetUsed ?? 0) / sleeve.budgetLimit!, width: 56, pct: false)),
            if (w != null)
              item('Quota', Line([
                sp(context, '${subscriptionLetter(inc.subscription)} ${w.label} ', color: p.dim, size: kSmall),
                sp(context, '${w.usedPct!.round()}%', size: kSmall,
                    color: w.usedPct! >= 95 ? p.alarm : w.usedPct! >= 80 ? p.warn : p.dim),
                if (w.resetsAt != null)
                  sp(
                    context,
                    w.resetsAt!.difference(now).isNegative
                        ? '  resetting'
                        : '  resets in ${span(w.resetsAt!.difference(now))}',
                    color: p.faint,
                    size: kSmall,
                  ),
              ]))
            else
              item('Quota', v('-')),
            if (sleeve.branch != null) _branch(context, sleeve.branch!),
          ],
        ),
      );
    }
    const tips = {
      1: 'L1: Answers only (hide tool calls and thinking)',
      2: 'L2: Grouped run tickers (tap to inspect steps)',
      3: 'L3: Individual collapsed tool calls and thinking',
      4: 'L4: Expanded tool calls and thinking',
    };
    final detailPicker = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var lvl = 1; lvl <= 4; lvl++) ...[
          if (lvl > 1) const SizedBox(width: 2),
          Btn(
            'L$lvl',
            dense: true,
            kind: BtnKind.ghost,
            active: detailLevel == lvl,
            tooltip: tips[lvl],
            onTap: () => onDetailLevel(lvl),
          ),
        ],
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: stats),
            const SizedBox(width: 12),
            detailPicker,
          ],
        ),
        if (parkReason != null && parkReason.isNotEmpty)
          banner('Parked: $parkReason', p.alarm),
        if (warning != null && warning.isNotEmpty)
          banner(warning, p.warn),
      ],
    );
  }

  Widget _branch(BuildContext context, String b) => Row(mainAxisSize: MainAxisSize.min, children: [
    Icon16(Glyph.branch, color: pal(context).faint, size: 13),
    const SizedBox(width: 5),
    T(b, mono: true, size: kSmall, color: pal(context).dim),
  ]);
}

class _SleeveDiffPane extends StatefulWidget {
  const _SleeveDiffPane({
    super.key,
    required this.sleeveId,
    required this.sleeveName,
    required this.onClose,
  });

  final String sleeveId;
  final String sleeveName;
  final VoidCallback onClose;

  @override
  State<_SleeveDiffPane> createState() => _SleeveDiffPaneState();
}

class _SleeveDiffPaneState extends State<_SleeveDiffPane> {
  bool _statOnly = false;
  bool _loading = false;
  SleeveDiff? _diff;
  String? _diffSleeveId;
  bool? _diffStatOnly;
  String? _error;
  int _gen = 0;

  SleeveDiff? get _currentDiff =>
      (_diffSleeveId == widget.sleeveId && _diffStatOnly == _statOnly) ? _diff : null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_load());
    });
  }

  @override
  void didUpdateWidget(_SleeveDiffPane old) {
    super.didUpdateWidget(old);
    if (old.sleeveId != widget.sleeveId) {
      _gen++;
      _diff = null;
      _diffSleeveId = null;
      _diffStatOnly = null;
      _error = null;
      _loading = true;
      final sleeveId = widget.sleeveId;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.sleeveId == sleeveId) {
          unawaited(_load());
        }
      });
    }
  }

  Future<void> _load() async {
    final app = AppScope.of(context);
    final gen = ++_gen;
    final sleeveId = widget.sleeveId;
    final statOnly = _statOnly;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final d = await app.hub.getSleeveDiff(sleeveId, statOnly: statOnly);
      if (!mounted || gen != _gen || sleeveId != widget.sleeveId || statOnly != _statOnly) return;
      setState(() {
        _diff = d;
        _diffSleeveId = sleeveId;
        _diffStatOnly = statOnly;
        _error = null;
        _loading = false;
      });
    } catch (e) {
      if (!mounted || gen != _gen) return;
      setState(() {
        _error = e is StateError ? e.message : '$e';
        _loading = false;
      });
    }
  }

  void _toggleStatOnly() {
    setState(() {
      _statOnly = !_statOnly;
      _diff = null;
      _diffSleeveId = null;
      _diffStatOnly = null;
      _error = null;
    });
    unawaited(_load());
  }

  Widget _monoBox(Palette p, String text) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
    decoration: BoxDecoration(
      color: p.dark ? p.side : p.raised,
      borderRadius: BorderRadius.circular(kRadius),
      border: Border.all(color: p.line),
    ),
    child: T(text, mono: true, size: 12, maxLines: null, height: 1.45),
  );

  @override
  Widget build(BuildContext context) {
    final p = pal(context);
    final d = _currentDiff;
    return ColoredBox(
      color: p.bg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            height: 48,
            padding: const EdgeInsets.fromLTRB(14, 0, 8, 0),
            decoration: BoxDecoration(border: Border(bottom: BorderSide(color: p.line))),
            child: Row(
              children: [
                Icon16(Glyph.branch, color: p.dim, size: 14),
                const SizedBox(width: 8),
                Expanded(
                  child: T('Diff: ${widget.sleeveName}', weight: FontWeight.w600, size: kBase),
                ),
                Btn(
                  'Stat only',
                  dense: true,
                  active: _statOnly,
                  onTap: _toggleStatOnly,
                ),
                const SizedBox(width: 4),
                Btn(
                  _loading ? '...' : 'Refresh',
                  dense: true,
                  onTap: _loading ? null : () => unawaited(_load()),
                ),
                const SizedBox(width: 2),
                IconBtn(Glyph.close, tooltip: 'Close diff', onTap: widget.onClose, size: 28),
              ],
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(14),
              children: [
                if (_error != null) ...[
                  Panel(
                    accent: p.alarm,
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        T('Could not load diff: $_error', color: p.alarm, size: kSmall, maxLines: 4),
                        const SizedBox(height: 8),
                        Btn('Retry', dense: true, onTap: () => unawaited(_load())),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                if (d == null && _error == null)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 20),
                    child: T('Loading diff...', color: p.faint),
                  ),
                if (d != null) ...[
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (d.branch.isNotEmpty)
                        Pill(d.branch, color: p.accent, mono: true),
                      if (d.head.isNotEmpty)
                        Hover(
                          onTap: () {
                            unawaited(Clipboard.setData(ClipboardData(text: d.head)));
                            AppScope.of(context).say('Copied HEAD commit');
                          },
                          tooltip: 'Copy HEAD:\n${d.head}',
                          builder: (c, hot, down, focus) => Pill(
                            d.head.length > 10 ? d.head.substring(0, 10) : d.head,
                            color: hot ? p.fg : p.dim,
                            mono: true,
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  const Label('Status'),
                  const SizedBox(height: 4),
                  _monoBox(p, d.status.trim().isEmpty ? 'Working tree clean' : d.status.trimRight()),
                  if (d.recentCommits.trim().isNotEmpty) ...[
                    const SizedBox(height: 12),
                    const Label('Recent commits'),
                    const SizedBox(height: 4),
                    _monoBox(p, d.recentCommits.trimRight()),
                  ],
                  if (d.diffStat.trim().isNotEmpty) ...[
                    const SizedBox(height: 12),
                    const Label('Diff stat'),
                    const SizedBox(height: 4),
                    _monoBox(p, d.diffStat.trimRight()),
                  ],
                  if (d.truncated) ...[
                    const SizedBox(height: 12),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                      decoration: BoxDecoration(
                        color: Color.alphaBlend(p.tint(p.warn, 0.08), p.surface),
                        borderRadius: BorderRadius.circular(kRadius),
                        border: Border.all(color: p.warn.withValues(alpha: 0.35)),
                      ),
                      child: Row(
                        children: [
                          Icon16(Glyph.alert, color: p.warn, size: 13),
                          const SizedBox(width: 8),
                          Expanded(
                            child: T('Diff output truncated by the hub.', color: p.warn, size: kSmall, maxLines: 2),
                          ),
                        ],
                      ),
                    ),
                  ],
                  if (!_statOnly && d.diff.trim().isNotEmpty) ...[
                    const SizedBox(height: 12),
                    const Label('Patch'),
                    const SizedBox(height: 4),
                    CodeBlock(text: d.diff, lang: 'diff'),
                  ] else if (!_statOnly && d.diff.trim().isEmpty) ...[
                    const SizedBox(height: 12),
                    T('No uncommitted patch diff.', color: p.faint, size: kSmall),
                  ],
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

enum _TerminalOp { idle, connecting, switching, closing }

class _TerminalView extends StatefulWidget {
  const _TerminalView({super.key, required this.sleeve, required this.onBack});

  final Sleeve sleeve;
  final VoidCallback onBack;

  @override
  State<_TerminalView> createState() => _TerminalViewState();
}

class _TerminalViewState extends State<_TerminalView> {
  static const int _maxWriteBytes = 16384;

  final _input = TextEditingController();
  final _inputFocus = FocusNode();
  final _scroll = ScrollController();
  final VtTerminalBuffer _vt = VtTerminalBuffer();

  final List<String> _writeQueue = [];
  bool _writing = false;
  String? _pendingInputClear;

  TerminalStatus? _status;
  int? _sessionId;
  int _offset = 0;
  int _cols = 120;
  int _rows = 36;
  int? _lastSentCols;
  int? _lastSentRows;
  Timer? _resizeTimer;

  bool _metricsValid = false;
  double? _metricsFontSize;
  double? _metricsHeight;
  String? _metricsFamily;
  TextScaler? _metricsScaler;
  double _cellWidth = 7.5;
  double _cellHeight = 18.0;

  bool _shell = false;
  _TerminalOp _op = _TerminalOp.idle;
  bool _active = false;
  bool _exited = false;
  int? _exitCode;
  String? _error;
  String? _inputError;
  bool _followTail = true;
  bool _disposed = false;
  int _epoch = 0;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_disposed && mounted) {
        unawaited(_connect(resetOffset: false));
      }
    });
  }

  int _nextEpoch() {
    final next = ++_epoch;
    _resizeTimer?.cancel();
    _writeQueue.clear();
    _pendingInputClear = null;
    _writing = false;
    return next;
  }

  @override
  void didUpdateWidget(_TerminalView old) {
    super.didUpdateWidget(old);
    if (old.sleeve.id != widget.sleeve.id) {
      _nextEpoch();
      _sessionId = null;
      _offset = 0;
      _vt.clear();
      _active = false;
      _exited = false;
      _exitCode = null;
      _error = null;
      _inputError = null;
      _status = null;
      _lastSentCols = null;
      _lastSentRows = null;
      _followTail = true;
      _op = _TerminalOp.idle;
      final sleeveId = widget.sleeve.id;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_disposed && mounted && widget.sleeve.id == sleeveId) {
          unawaited(_connect(resetOffset: true));
        }
      });
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _nextEpoch();
    _scroll.removeListener(_onScroll);
    _scroll.dispose();
    _input.dispose();
    _inputFocus.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    final pos = _scroll.position;
    final nearBottom = (pos.maxScrollExtent - pos.pixels) < 48;
    _followTail = nearBottom;
  }

  void _scrollToBottomIfFollowing() {
    if (!_followTail || _disposed || !mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_disposed || !mounted || !_followTail || !_scroll.hasClients) return;
      _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  void _measureAndResize(
    AppScope app,
    BoxConstraints constraints,
    TextStyle base,
    double pad,
    TextScaler scaler,
  ) {
    if (!_metricsValid ||
        _metricsFontSize != base.fontSize ||
        _metricsHeight != base.height ||
        _metricsFamily != base.fontFamily ||
        _metricsScaler != scaler) {
      final tp = TextPainter(
        text: TextSpan(text: 'M', style: base),
        textDirection: TextDirection.ltr,
        textScaler: scaler,
      )..layout();
      final fallbackSize = base.fontSize ?? 12.5;
      _cellWidth = tp.width > 0 ? tp.width : fallbackSize * 0.6;
      _cellHeight = tp.height > 0 ? tp.height : fallbackSize * (base.height ?? 1.45);
      tp.dispose();
      _metricsFontSize = base.fontSize;
      _metricsHeight = base.height;
      _metricsFamily = base.fontFamily;
      _metricsScaler = scaler;
      _metricsValid = true;
    }

    final availW = math.max(0.0, constraints.maxWidth - pad * 2);
    final availH = math.max(0.0, constraints.maxHeight - pad * 2);
    final cols = (availW / _cellWidth).floor().clamp(VtTerminalBuffer.minCols, VtTerminalBuffer.maxCols);
    final rows = (availH / _cellHeight).floor().clamp(VtTerminalBuffer.minRows, VtTerminalBuffer.maxRows);
    if (cols != _cols || rows != _rows) {
      _cols = cols;
      _rows = rows;
      _vt.resize(cols, rows);
    }
    if (app.connected &&
        _active &&
        !_exited &&
        _op == _TerminalOp.idle &&
        (cols != _lastSentCols || rows != _lastSentRows)) {
      _resizeTimer?.cancel();
      final sleeveId = widget.sleeve.id;
      final targetCols = cols;
      final targetRows = rows;
      _resizeTimer = Timer(const Duration(milliseconds: 150), () {
        if (_disposed || !mounted) return;
        if (!app.connected || !_active || _exited || _op != _TerminalOp.idle) return;
        if (targetCols == _lastSentCols && targetRows == _lastSentRows) return;
        _lastSentCols = targetCols;
        _lastSentRows = targetRows;
        unawaited(
          app.hub.resizeTerminal(sleeveId, targetCols, targetRows).catchError((_) {
            if (_lastSentCols == targetCols && _lastSentRows == targetRows) {
              _lastSentCols = null;
              _lastSentRows = null;
            }
          }),
        );
      });
    }
  }

  Future<void> _connect({required bool resetOffset}) async {
    if (_op != _TerminalOp.idle) return;
    final app = AppScope.of(context);
    final wasExited = _exited;
    final epoch = _nextEpoch();
    final shouldReset = resetOffset || wasExited;
    setState(() {
      _op = _TerminalOp.connecting;
      _error = null;
      _inputError = null;
      if (shouldReset) {
        _sessionId = null;
        _offset = 0;
        _vt.clear();
        _active = false;
        _exited = false;
        _exitCode = null;
        _lastSentCols = null;
        _lastSentRows = null;
      }
    });
    try {
      await _connectInner(
        app,
        shell: _shell,
        epoch: epoch,
        replace: false,
        forceReset: shouldReset,
      );
    } catch (e) {
      if (_disposed || !mounted || epoch != _epoch) return;
      setState(() {
        _active = false;
        _error = e is StateError ? e.message : '$e';
      });
    } finally {
      if (mounted && epoch == _epoch) {
        setState(() => _op = _TerminalOp.idle);
      }
    }
  }

  Future<void> _connectInner(
    AppScope app, {
    required bool shell,
    required int epoch,
    bool replace = false,
    bool forceReset = false,
  }) async {
    final sleeveId = widget.sleeve.id;
    final cols = _cols;
    final rows = _rows;
    final wasExited = _exited;
    final st = await app.hub.takeoverTerminal(
      sleeveId,
      cols: cols,
      rows: rows,
      shell: shell,
      replace: replace,
    );
    if (_disposed || !mounted || epoch != _epoch) return;
    setState(() {
      final sessionChanged =
          st.sessionId != 0 && _sessionId != null && st.sessionId != _sessionId;
      final shouldReset =
          forceReset || wasExited || sessionChanged || st.tailOffset < _offset;
      if (shouldReset) {
        _vt.clear();
        _offset = 0;
        _sessionId = null;
      }
      if (st.headOffset > _offset) {
        _vt.addDroppedBytes(st.headOffset - _offset);
        _offset = st.headOffset;
      }
      _status = st;
      if (st.active) _shell = st.shell;
      if (st.sessionId != 0) _sessionId = st.sessionId;
      _active = st.active;
      _exited = st.exited;
      _exitCode = st.exitCode;
      _lastSentCols = cols;
      _lastSentRows = rows;
    });
    unawaited(_pollLoop(app, sleeveId, epoch));
  }

  Future<void> _pollLoop(AppScope app, String sleeveId, int epoch) async {
    while (!_disposed && mounted && epoch == _epoch) {
      try {
        final chunk = await app.hub.readTerminal(
          sleeveId,
          offset: _offset,
          waitMs: 1200,
        );
        if (_disposed || !mounted || epoch != _epoch) return;
        Uint8List? rawBytes;
        if (chunk.dataB64.isNotEmpty) {
          try {
            rawBytes = base64Decode(chunk.dataB64);
          } on FormatException catch (e) {
            setState(() {
              _error = 'Invalid base64 terminal data: ${e.message}';
            });
            break;
          }
        }
        final hasData = rawBytes != null && rawBytes.isNotEmpty;
        setState(() {
          if (chunk.dropped > 0) _vt.addDroppedBytes(chunk.dropped);
          _offset = chunk.nextOffset;
          if (rawBytes != null && rawBytes.isNotEmpty) {
            _vt.addBytes(rawBytes);
          }
          _active = chunk.active;
          _exited = chunk.exited;
          _exitCode = chunk.exitCode;
          _error = null;
        });
        if (hasData) _scrollToBottomIfFollowing();
        if (chunk.exited || !chunk.active) break;
      } catch (e) {
        if (_disposed || !mounted || epoch != _epoch) return;
        setState(() {
          _active = false;
          _error = e is StateError ? e.message : '$e';
        });
        break;
      }
    }
  }

  void _enqueueWrite(String text, {String? fromInputText}) {
    final app = AppScope.of(context);
    if (!app.connected || !_active || _exited || _op != _TerminalOp.idle) return;
    final encodedLen = utf8.encode(text).length;
    if (encodedLen > _maxWriteBytes) {
      setState(() {
        _inputError = 'Input exceeds $_maxWriteBytes bytes ($encodedLen bytes).';
      });
      return;
    }
    if (_inputError != null) {
      setState(() => _inputError = null);
    }
    _writeQueue.add(text);
    if (fromInputText != null) {
      _pendingInputClear = fromInputText;
    }
    if (!_writing) {
      unawaited(_drainWrites(app, widget.sleeve.id, _epoch));
    }
  }

  Future<void> _drainWrites(AppScope app, String sleeveId, int epoch) async {
    final opEpoch = _epoch;
    if (_writing || opEpoch != epoch) return;
    _writing = true;
    try {
      while (!_disposed && mounted && opEpoch == _epoch && _writeQueue.isNotEmpty) {
        final chunk = _writeQueue.removeAt(0);
        final raw = utf8.encode(chunk);
        await app.hub.writeTerminal(sleeveId, base64Encode(raw));
        if (_disposed || !mounted || opEpoch != _epoch) return;
        final pending = _pendingInputClear;
        if (pending != null && chunk == '$pending\r') {
          if (_input.text == pending) _input.clear();
          _pendingInputClear = null;
        }
        if (_inputError != null) {
          setState(() => _inputError = null);
        }
      }
    } catch (e) {
      if (!_disposed && mounted && opEpoch == _epoch) {
        _writeQueue.clear();
        _pendingInputClear = null;
        final msg = e is StateError ? e.message : '$e';
        setState(() => _inputError = 'Write failed: $msg');
        app.say(msg, level: Level.alarm);
      }
    } finally {
      if (opEpoch == _epoch) _writing = false;
    }
  }

  void _sendBytes(List<int> raw) {
    _enqueueWrite(String.fromCharCodes(raw));
  }

  void _sendLine() {
    final text = _input.text;
    _followTail = true;
    _enqueueWrite('$text\r', fromInputText: text);
    if (!_disposed && mounted) _inputFocus.requestFocus();
  }

  Future<void> _toggleShell() async {
    if (_op != _TerminalOp.idle) return;
    final app = AppScope.of(context);
    final epoch = _nextEpoch();
    final nextShell = !_shell;
    setState(() {
      _op = _TerminalOp.switching;
      _error = null;
      _inputError = null;
    });
    try {
      await _connectInner(
        app,
        shell: nextShell,
        epoch: epoch,
        replace: true,
        forceReset: true,
      );
    } catch (e) {
      if (_disposed || !mounted || epoch != _epoch) return;
      setState(() {
        _active = false;
        _error = e is StateError ? e.message : '$e';
      });
    } finally {
      if (mounted && epoch == _epoch) {
        setState(() => _op = _TerminalOp.idle);
      }
    }
  }

  Future<void> _closeAndResume() async {
    if (_op != _TerminalOp.idle) return;
    final app = AppScope.of(context);
    final epoch = _nextEpoch();
    setState(() {
      _op = _TerminalOp.closing;
      _error = null;
    });
    try {
      await app.hub.closeTerminal(widget.sleeve.id, resumeHeadless: true);
      if (_disposed || !mounted || epoch != _epoch) return;
      widget.onBack();
    } catch (e) {
      if (_disposed || !mounted || epoch != _epoch) return;
      setState(() {
        _active = false;
        _error = e is StateError ? e.message : '$e';
      });
    } finally {
      if (mounted && epoch == _epoch) {
        setState(() => _op = _TerminalOp.idle);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = pal(context);
    final phone = Look.of(context).phone;
    final base = monoStyle(p, size: 12.5, height: 1.45);
    final defaultBg = p.dark ? const Color(0xFF0A0B0D) : p.raised;
    final defaultFg = base.color ?? p.fg;
    final busy = _op != _TerminalOp.idle;
    final connecting = _op == _TerminalOp.connecting;
    final switching = _op == _TerminalOp.switching;
    final closing = _op == _TerminalOp.closing;
    final canWrite = app.connected && _active && !_exited && !busy;
    final pad = phone ? 12.0 : 16.0;
    final scaler = MediaQuery.textScalerOf(context);
    final span = _vt.isEmpty
        ? TextSpan(
            text: connecting
                ? 'Connecting to terminal...\n'
                : (switching ? 'Switching terminal...\n' : ''),
            style: base.copyWith(color: defaultFg),
          )
        : _vt.buildTextSpan(base, defaultFg, defaultBg);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: EdgeInsets.symmetric(horizontal: phone ? 12 : 20, vertical: 10),
          decoration: BoxDecoration(border: Border(bottom: BorderSide(color: p.line))),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              IconBtn(Glyph.back, tooltip: 'Detach UI (keep hub PTY open)', onTap: widget.onBack),
              T('Terminal: ${widget.sleeve.name}', size: kTitle, weight: FontWeight.w600),
              Pill(
                _exited
                    ? 'Exited (${_exitCode ?? '?'})'
                    : (connecting
                          ? 'Connecting'
                          : (switching
                                ? 'Switching'
                                : (closing ? 'Closing' : (_shell ? 'Shell' : 'Takeover')))),
                color: _exited ? p.dim : (busy ? p.info : p.warn),
                dot: true,
              ),
              if (_status?.command case final cmd? when cmd.isNotEmpty)
                T(cmd, mono: true, size: kSmall, color: p.faint),
              Btn(
                'Reconnect',
                dense: true,
                onTap: busy ? null : () => unawaited(_connect(resetOffset: false)),
              ),
              Btn(
                switching ? 'Switching...' : (_shell ? 'Shell: on' : 'Shell'),
                dense: true,
                active: _shell,
                tooltip: 'Switch between harness and shell terminal',
                onTap: busy ? null : () => unawaited(_toggleShell()),
              ),
              Btn(
                closing ? 'Closing...' : 'Close & resume chat',
                dense: true,
                kind: BtnKind.danger,
                onTap: busy ? null : () => unawaited(_closeAndResume()),
              ),
              Btn(
                'Back to chat',
                dense: true,
                kind: BtnKind.ghost,
                tooltip: 'Detach UI without closing the hub PTY',
                onTap: widget.onBack,
              ),
            ],
          ),
        ),
        if (_vt.droppedBytes > 0)
          Container(
            padding: EdgeInsets.symmetric(horizontal: phone ? 12 : 20, vertical: 6),
            decoration: BoxDecoration(
              color: Color.alphaBlend(p.tint(p.warn, 0.08), p.bg),
              border: Border(bottom: BorderSide(color: p.warn.withValues(alpha: 0.35))),
            ),
            child: Row(
              children: [
                Icon16(Glyph.alert, color: p.warn, size: 13),
                const SizedBox(width: 8),
                Expanded(
                  child: T('Dropped ${_vt.droppedBytes} bytes from terminal ring buffer.',
                      color: p.warn, size: kSmall, maxLines: 2),
                ),
              ],
            ),
          ),
        if (_error != null)
          Container(
            padding: EdgeInsets.symmetric(horizontal: phone ? 12 : 20, vertical: 6),
            decoration: BoxDecoration(
              color: Color.alphaBlend(p.tint(p.alarm, 0.08), p.bg),
              border: Border(bottom: BorderSide(color: p.alarm.withValues(alpha: 0.35))),
            ),
            child: Row(
              children: [
                Icon16(Glyph.alert, color: p.alarm, size: 13),
                const SizedBox(width: 8),
                Expanded(
                  child: T('Terminal error: $_error', color: p.alarm, size: kSmall, maxLines: 2),
                ),
                const SizedBox(width: 8),
                Btn('Reconnect', dense: true, onTap: busy ? null : () => unawaited(_connect(resetOffset: false))),
              ],
            ),
          ),
        if (_exited)
          Container(
            padding: EdgeInsets.symmetric(horizontal: phone ? 12 : 20, vertical: 6),
            decoration: BoxDecoration(
              color: p.surface,
              border: Border(bottom: BorderSide(color: p.line)),
            ),
            child: T(
              'Terminal process exited with code ${_exitCode ?? '?'}. Use Reconnect or Close & resume chat.',
              color: p.dim,
              size: kSmall,
              maxLines: 2,
            ),
          ),
        Expanded(
          child: ColoredBox(
            color: defaultBg,
            child: LayoutBuilder(
              builder: (context, constraints) {
                _measureAndResize(app, constraints, base, pad, scaler);
                return SingleChildScrollView(
                  controller: _scroll,
                  padding: EdgeInsets.all(pad),
                  child: Text.rich(
                    span,
                    style: base,
                    softWrap: true,
                  ),
                );
              },
            ),
          ),
        ),
        Container(
          padding: EdgeInsets.fromLTRB(phone ? 10 : 20, 10, phone ? 10 : 20, phone ? 10 : 14),
          decoration: BoxDecoration(
            color: p.surface,
            border: Border(top: BorderSide(color: p.line)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Field(
                      controller: _input,
                      focusNode: _inputFocus,
                      mono: true,
                      enabled: canWrite,
                      hint: 'Send input to PTY (Enter appends CR)',
                      onSubmit: (_) => _sendLine(),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Btn(
                    'Send + Enter',
                    kind: BtnKind.primary,
                    dense: true,
                    onTap: canWrite ? _sendLine : null,
                  ),
                ],
              ),
              if (_inputError != null) ...[
                const SizedBox(height: 6),
                T(_inputError!, color: p.alarm, size: kSmall, maxLines: 2),
              ],
              const SizedBox(height: 8),
              Buttons([
                Btn('Ctrl+C', dense: true, onTap: canWrite ? () => _sendBytes(const [0x03]) : null),
                Btn('Ctrl+D', dense: true, onTap: canWrite ? () => _sendBytes(const [0x04]) : null),
                Btn('Esc', dense: true, onTap: canWrite ? () => _sendBytes(const [0x1b]) : null),
                Btn('Tab', dense: true, onTap: canWrite ? () => _sendBytes(const [0x09]) : null),
                Btn('Up', dense: true, onTap: canWrite ? () => _sendBytes(const [0x1b, 0x5b, 0x41]) : null),
                Btn('Down', dense: true, onTap: canWrite ? () => _sendBytes(const [0x1b, 0x5b, 0x42]) : null),
                T('offset $_offset  ${_cols}x$_rows', mono: true, size: kSmall, color: p.faint),
              ], spacing: 6),
            ],
          ),
        ),
      ],
    );
  }
}

class _ChildrenBar extends StatelessWidget {
  const _ChildrenBar({
    required this.children,
    required this.expanded,
    required this.onToggle,
  });

  final List<Sleeve> children;
  final bool expanded;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = pal(context);
    var running = 0;
    var idle = 0;
    var blocked = 0;
    var parked = 0;
    var stopped = 0;
    for (final c in children) {
      if (c.lifecycle == Lifecycle.running) {
        final act = c.activity;
        if (act == ActivityState.idle) {
          idle++;
        } else if (act == ActivityState.blocked) {
          blocked++;
        } else if (act == ActivityState.ended) {
          stopped++;
        } else {
          running++;
        }
      } else if (c.lifecycle == Lifecycle.parked) {
        parked++;
      } else if (c.lifecycle == Lifecycle.stopped ||
          c.lifecycle == Lifecycle.stopping ||
          c.lifecycle == Lifecycle.removed) {
        stopped++;
      } else {
        running++;
      }
    }
    return Container(
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(kRadius),
        border: Border.all(color: p.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Hover(
            onTap: onToggle,
            builder: (c, hot, down, focus) => Container(
              height: 30,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              decoration: BoxDecoration(
                color: hot ? p.hover : null,
                borderRadius: expanded
                    ? const BorderRadius.vertical(top: Radius.circular(kRadius))
                    : BorderRadius.circular(kRadius),
              ),
              child: Row(
                children: [
                  Icon16(expanded ? Glyph.chevronDown : Glyph.chevronRight, color: p.faint, size: 12),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Line([
                      sp(context, 'Children', weight: FontWeight.w500, size: kSmall),
                      sp(context, '  ·  $running running', color: running > 0 ? p.ok : p.faint, size: kSmall),
                      sp(context, '  ·  $idle idle', color: p.dim, size: kSmall),
                      if (blocked > 0)
                        sp(context, '  ·  $blocked blocked', color: p.warn, size: kSmall, weight: FontWeight.w600),
                      if (parked > 0)
                        sp(context, '  ·  $parked parked', color: p.alarm, size: kSmall, weight: FontWeight.w600),
                      if (stopped > 0)
                        sp(context, '  ·  $stopped stopped', color: p.faint, size: kSmall),
                    ]),
                  ),
                  T('${children.length}', color: p.faint, size: kSmall),
                ],
              ),
            ),
          ),
          if (expanded) ...[
            Container(height: 1, color: p.line),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 180),
              child: ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.symmetric(vertical: 4),
                children: [
                  for (final child in children)
                    Hover(
                      onTap: () => app.openSleeve(child.id),
                      builder: (c, hot, down, focus) {
                        final st = sleeveStatus(p, child);
                        return Container(
                          height: 28,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          color: hot ? p.hover : null,
                          child: Row(
                            children: [
                              StatusDot(st),
                              const SizedBox(width: 8),
                              Expanded(child: T(child.name, size: kSmall, weight: FontWeight.w500)),
                              T(st.word, size: kSmall, color: st.color),
                            ],
                          ),
                        );
                      },
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// The transcript, newest at the bottom, supporting detail levels L1 through L4.
class TranscriptView extends StatefulWidget {
  const TranscriptView({
    super.key,
    required this.sleeveId,
    this.envoy = false,
    this.detailLevel = 2,
  });

  final String sleeveId;
  final bool envoy;
  final int detailLevel;

  @override
  State<TranscriptView> createState() => _TranscriptViewState();
}

class _TranscriptViewState extends State<TranscriptView> {
  final Set<String> _toggled = {};
  int? _inspectedRunSeq;
  StreamSubscription<TranscriptSnapshot>? _sub;
  HubClient? _hub;
  late TranscriptSnapshot _snap;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _listen();
  }

  @override
  void didUpdateWidget(TranscriptView old) {
    super.didUpdateWidget(old);
    if (old.sleeveId != widget.sleeveId) {
      _toggled.clear();
      _inspectedRunSeq = null;
      _listen();
    } else if (old.detailLevel != widget.detailLevel) {
      _toggled.clear();
      if (widget.detailLevel != 2) _inspectedRunSeq = null;
    }
  }

  void _listen() {
    final hub = AppScope.of(context).hub;
    if (_sub != null && _hub == hub && _snap.transcript.sleeveId == widget.sleeveId) return;
    unawaited(_sub?.cancel());
    _hub = hub;
    _snap = hub.transcriptSnapshot(widget.sleeveId);
    _sub = hub.transcriptSnapshots(widget.sleeveId).listen((s) {
      if (mounted) setState(() => _snap = s);
    });
  }

  @override
  void dispose() {
    unawaited(_sub?.cancel());
    super.dispose();
  }

  void _openRun(RunActivityRow run, bool wide) {
    if (wide) {
      setState(() {
        _inspectedRunSeq = _inspectedRunSeq == run.seq ? null : run.seq;
      });
      return;
    }
    final hub = AppScope.of(context).hub;
    final sleeveId = widget.sleeveId;
    final initial = hub.transcriptSnapshot(sleeveId);
    final seq = run.seq;
    unawaited(showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: pal(context).surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(12)),
      ),
      builder: (c) => DraggableScrollableSheet(
        initialChildSize: 0.6,
        minChildSize: 0.35,
        maxChildSize: 0.9,
        expand: false,
        builder: (c, controller) => StreamBuilder<TranscriptSnapshot>(
          stream: hub.transcriptSnapshots(sleeveId),
          initialData: initial,
          builder: (c, snapshot) {
            final liveSnap = snapshot.data ?? initial;
            final liveRows = groupTranscriptRuns(foldTranscript(liveSnap.transcript.entries));
            final liveRun = liveRows
                    .whereType<RunActivityRow>()
                    .where((r) => r.seq == seq)
                    .firstOrNull ??
                run;
            return _RunStepsPanel(
              run: liveRun,
              scrollController: controller,
              onClose: () => Navigator.of(c).pop(),
            );
          },
        ),
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = pal(context);
    final folded = foldTranscript(_snap.transcript.entries);
    final rows = switch (widget.detailLevel) {
      1 => [
        for (final r in folded)
          if (r is! ToolRow && !(r is TextRow && r.thinking)) r,
      ],
      2 => groupTranscriptRuns(folded),
      _ => folded,
    };
    final phone = Look.of(context).phone;
    if (folded.isEmpty) {
      if (_snap.error != null) {
        return Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 40, horizontal: 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon16(Glyph.alert, color: p.alarm, size: 24),
                const SizedBox(height: 12),
                T('Could not load transcript', weight: FontWeight.w500, color: p.alarm),
                const SizedBox(height: 4),
                T(_snap.error!, color: p.dim, size: kSmall, maxLines: 3, align: TextAlign.center),
                const SizedBox(height: 14),
                Btn(
                  'Retry',
                  kind: BtnKind.primary,
                  onTap: () => app.hub.retryTranscript(widget.sleeveId),
                ),
              ],
            ),
          ),
        );
      }
      if (_snap.loading) {
        return const EmptyState('Loading transcript...', glyph: Glyph.envoy);
      }
      return EmptyState(widget.envoy ? 'No messages yet' : 'Nothing in this transcript yet',
          glyph: Glyph.envoy, detail: widget.envoy ? 'Ask Envoy anything below.' : null);
    }
    final s = app.state.sleeve(widget.sleeveId);
    final harness = s?.incarnation?.harness;
    final defaultOpen = widget.detailLevel == 4;
    final inspected = (widget.detailLevel == 2 && _inspectedRunSeq != null)
        ? rows.whereType<RunActivityRow>().where((r) => r.seq == _inspectedRunSeq).firstOrNull
        : null;
    final mainArea = LayoutBuilder(
      builder: (c, box) {
        final wide = box.maxWidth >= 1040;
        final list = ListView.builder(
          reverse: true,
          padding: EdgeInsets.fromLTRB(phone ? 12 : 24, 12, phone ? 12 : 24, 16),
          itemCount: rows.length,
          itemBuilder: (c, i) {
            final r = rows[rows.length - 1 - i];
            final prev = rows.length - 2 - i >= 0 ? rows[rows.length - 2 - i] : null;
            final key = switch (r) {
              ToolRow(:final seq) => 't:$seq',
              TextRow(thinking: true, :final seq) => 'r:$seq',
              _ => '',
            };
            final isOpen = defaultOpen ? !_toggled.contains(key) : _toggled.contains(key);
            final who = _speaker(r);
            final head = who != null && (r is UserRow || prev == null || _speaker(prev) != who);
            return _column(_EntryRow(
              row: r,
              envoy: widget.envoy,
              harness: harness,
              head: head,
              open: isOpen,
              selected: r is RunActivityRow && r.seq == _inspectedRunSeq,
              onOpenRun: r is RunActivityRow ? () => _openRun(r, wide) : null,
              onToggle: () => setState(() {
                if (!_toggled.remove(key)) _toggled.add(key);
              }),
            ));
          },
        );
        if (!wide || inspected == null) return list;
        return Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(child: list),
            Container(width: 1, color: p.line),
            SizedBox(
              width: 380,
              child: ColoredBox(
                color: p.surface,
                child: _RunStepsPanel(
                  run: inspected,
                  onClose: () => setState(() => _inspectedRunSeq = null),
                ),
              ),
            ),
          ],
        );
      },
    );
    if (_snap.error == null) return mainArea;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: EdgeInsets.fromLTRB(phone ? 12 : 24, 6, phone ? 12 : 24, 6),
          decoration: BoxDecoration(
            color: p.tint(p.alarm, 0.08),
            border: Border(bottom: BorderSide(color: p.alarm.withValues(alpha: 0.35))),
          ),
          child: Row(
            children: [
              Icon16(Glyph.alert, color: p.alarm, size: 14),
              const SizedBox(width: 8),
              Expanded(child: T('Transcript refresh failed: ${_snap.error}', color: p.alarm, size: kSmall, maxLines: 2)),
              const SizedBox(width: 8),
              Btn('Retry', dense: true, onTap: () => app.hub.retryTranscript(widget.sleeveId)),
            ],
          ),
        ),
        Expanded(child: mainArea),
      ],
    );
  }

  /// Who a row speaks for, for grouping rows under one header; null for system lines.
  static String? _speaker(ChatRow r) => switch (r) {
    UserRow(:final msg) => 'u:${msg.from}',
    TextRow() || ToolRow() || ApprovalRow() || RunActivityRow() => 'agent',
    LineRow() || CompactionRow() => null,
  };
}

class _EntryRow extends StatelessWidget {
  const _EntryRow({
    required this.row,
    required this.envoy,
    required this.harness,
    required this.head,
    required this.open,
    required this.onToggle,
    this.selected = false,
    this.onOpenRun,
  });

  final ChatRow row;
  final bool envoy;
  final Harness? harness;
  final bool head;
  final bool open;
  final VoidCallback onToggle;
  final bool selected;
  final VoidCallback? onOpenRun;

  @override
  Widget build(BuildContext context) {
    final p = pal(context);
    final phone = Look.of(context).phone;
    final r = row;
    final indent = phone ? 0.0 : 36.0;
    if (r is LineRow) return Padding(padding: EdgeInsets.only(left: indent), child: _LineEntry(row: r));
    if (r is CompactionRow) return Padding(padding: EdgeInsets.only(left: indent), child: _CompactionEntry(row: r));
    final Widget body = switch (r) {
      UserRow(:final msg, :final ack) => Line([
        sp(context, msg.text, size: kBody),
        if (ack == AckKind.confirmed) sp(context, '  ok', color: p.faint, size: kSmall),
      ], maxLines: null),
      TextRow(thinking: true) => _Thinking(row: r, open: open, onToggle: onToggle),
      TextRow(:final text, :final streaming) => Markdown(text: text, streaming: streaming),
      ToolRow() => _ToolBody(row: r, open: open, onToggle: onToggle),
      RunActivityRow() => _RunTickerRow(row: r, selected: selected, onTap: onOpenRun),
      ApprovalRow(:final request) => ApprovalBlock(approvalId: request.approvalId),
      LineRow() || CompactionRow() => const SizedBox.shrink(),
    };
    final copyText = switch (r) {
      UserRow(:final msg) => msg.text,
      TextRow(thinking: false, :final text) => text,
      _ => null,
    };
    if (!head) {
      return Padding(
        padding: EdgeInsets.only(left: indent, top: (r is ToolRow || r is RunActivityRow) ? 4 : 6),
        child: copyText == null
            ? body
            : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  body,
                  Align(
                    alignment: Alignment.centerRight,
                    child: Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: _CopyBtn(text: copyText),
                    ),
                  ),
                ],
              ),
      );
    }
    final (name, nameColor, avatar) = switch (r) {
      UserRow(:final msg) when msg.from == 'owner' => ('You', p.accent, _Avatar.letter('Y', p.accent)),
      UserRow(:final msg) => (msg.from, p.info, _Avatar.letter(msg.from, p.info)),
      _ when envoy => ('Envoy', p.fg, const _Avatar.logo()),
      _ => (harness == null ? 'Agent' : harnessName(harness!), p.fg, _Avatar.letter(
          harness == null ? 'A' : harnessName(harness!), p.dim)),
    };
    final steer = r is UserRow && r.msg.steer;
    return Padding(
      padding: const EdgeInsets.only(top: 18),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!phone) ...[avatar, const SizedBox(width: 12)],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(children: [
                  T(name, weight: FontWeight.w600, color: nameColor),
                  const SizedBox(width: 8),
                  T(hhmm(r.at), color: p.faint, size: kSmall),
                  if (steer) ...[const SizedBox(width: 8), Pill('steer', color: p.info)],
                  if (copyText != null) ...[const Spacer(), _CopyBtn(text: copyText)],
                ]),
                const SizedBox(height: 4),
                body,
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Avatar extends StatelessWidget {
  const _Avatar.letter(this.text, this.color) : logo = false;
  const _Avatar.logo() : text = '', color = null, logo = true;

  final String text;
  final Color? color;
  final bool logo;

  @override
  Widget build(BuildContext context) {
    final p = pal(context);
    if (logo) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(6),
        child: Image.asset('assets/logo.png', width: 24, height: 24, filterQuality: FilterQuality.medium),
      );
    }
    final c = color ?? p.dim;
    return Container(
      width: 24,
      height: 24,
      alignment: Alignment.center,
      decoration: BoxDecoration(color: p.tint(c, 0.16), borderRadius: BorderRadius.circular(6)),
      child: T(text.isEmpty ? '?' : text[0].toUpperCase(), color: c, size: kSmall, weight: FontWeight.w600),
    );
  }
}

/// Session starts, notices and exits as a quiet divider; turn footers as a faint line; errors in a
/// tinted box.
class _LineEntry extends StatelessWidget {
  const _LineEntry({required this.row});

  final LineRow row;

  @override
  Widget build(BuildContext context) {
    final p = pal(context);
    final r = row;
    final color = switch (r.level) {
      Level.info || Level.unknown => p.faint,
      Level.warn => p.warn,
      Level.alarm => p.alarm,
    };
    if (r.who == 'turn') {
      return Padding(
        padding: const EdgeInsets.only(top: 6),
        child: T(r.text.replaceAll('  ', '  ·  '), color: color, size: 11.5, mono: true),
      );
    }
    if (r.who == 'error' || r.level == Level.alarm) {
      return Padding(
        padding: const EdgeInsets.only(top: 10),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: p.tint(p.alarm, 0.08),
            borderRadius: BorderRadius.circular(kRadius),
            border: Border.all(color: p.alarm.withValues(alpha: 0.35)),
          ),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Padding(padding: const EdgeInsets.only(top: 2), child: Icon16(Glyph.alert, color: p.alarm, size: 14)),
            const SizedBox(width: 8),
            Expanded(child: T(r.text, color: p.alarm, maxLines: null, mono: r.text.contains('\n'))),
          ]),
        ),
      );
    }
    if (r.text.contains('\n')) {
      return Padding(
        padding: const EdgeInsets.only(top: 10),
        child: T(r.text, color: color, maxLines: null, mono: true, size: 12),
      );
    }
    return Padding(
      padding: const EdgeInsets.only(top: 14, bottom: 2),
      child: Row(children: [
        Expanded(child: Container(height: 1, color: p.line)),
        const SizedBox(width: 10),
        Flexible(flex: 4, child: T(r.text, color: color, size: kSmall, align: TextAlign.center, maxLines: 2)),
        const SizedBox(width: 10),
        Expanded(child: Container(height: 1, color: p.line)),
      ]),
    );
  }
}

/// Clickable compaction divider that opens a read-only summary modal.
class _CompactionEntry extends StatelessWidget {
  const _CompactionEntry({required this.row});

  final CompactionRow row;

  void _showSummary(BuildContext context) {
    final p = pal(context);
    final e = row.entry;
    final summary = (e.summary != null && e.summary!.trim().isNotEmpty)
        ? e.summary!.trim()
        : 'No summary provided by harness.';
    unawaited(showDialog<void>(
      context: context,
      builder: (c) => Dialog(
        backgroundColor: p.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(kCardRadius),
          side: BorderSide(color: p.edge),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680, maxHeight: 560),
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    const Expanded(child: T('Context compaction', size: kTitle, weight: FontWeight.w600)),
                    IconBtn(Glyph.close, tooltip: 'Close', onTap: () => Navigator.of(c).pop(), size: 26),
                  ],
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 12,
                  runSpacing: 6,
                  children: [
                    if (e.trigger != null && e.trigger!.isNotEmpty)
                      Pill('trigger: ${e.trigger}', color: p.info),
                    if (e.tokensBefore != null)
                      Pill('before: ${tokens(e.tokensBefore!)}', color: p.dim),
                    if (e.tokensAfter != null)
                      Pill('after: ${tokens(e.tokensAfter!)}', color: p.ok),
                    Pill(hhmm(row.at), color: p.faint),
                  ],
                ),
                const SizedBox(height: 12),
                Flexible(
                  child: Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: p.dark ? p.side : p.raised,
                      borderRadius: BorderRadius.circular(kRadius),
                      border: Border.all(color: p.line),
                    ),
                    child: SingleChildScrollView(
                      child: SelectableText(
                        summary,
                        style: monoStyle(p, size: 12.5, height: 1.55, color: e.summary == null || e.summary!.trim().isEmpty ? p.faint : p.fg),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Align(
                  alignment: Alignment.centerRight,
                  child: Btn('Close', dense: true, onTap: () => Navigator.of(c).pop()),
                ),
              ],
            ),
          ),
        ),
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final p = pal(context);
    final e = row.entry;
    final sizes = (e.tokensBefore == null || e.tokensAfter == null)
        ? ''
        : ' ${tokens(e.tokensBefore!)} -> ${tokens(e.tokensAfter!)}';
    final trigger = (e.trigger == null || e.trigger!.isEmpty) ? '' : ' (${e.trigger})';
    final hasSummary = e.summary != null && e.summary!.trim().isNotEmpty;
    return Padding(
      padding: const EdgeInsets.only(top: 14, bottom: 2),
      child: Hover(
        onTap: () => _showSummary(context),
        tooltip: 'View compaction details',
        builder: (c, hot, down, focus) => Row(children: [
          Expanded(child: Container(height: 1, color: hot ? p.info.withValues(alpha: 0.5) : p.line)),
          const SizedBox(width: 10),
          Flexible(
            flex: 4,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: T(
                    'context compacted$sizes$trigger',
                    color: hot ? p.info : p.faint,
                    size: kSmall,
                    align: TextAlign.center,
                  ),
                ),
                if (hasSummary) ...[
                  const SizedBox(width: 6),
                  T('summary', color: hot ? p.info : p.dim, size: 11, weight: FontWeight.w500),
                ],
              ],
            ),
          ),
          const SizedBox(width: 10),
          Expanded(child: Container(height: 1, color: hot ? p.info.withValues(alpha: 0.5) : p.line)),
        ]),
      ),
    );
  }
}

/// Collapsed L2 ticker line summarizing a contiguous run of tool calls and thoughts.
class _RunTickerRow extends StatelessWidget {
  const _RunTickerRow({
    required this.row,
    required this.selected,
    this.onTap,
  });

  final RunActivityRow row;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final p = pal(context);
    final parts = <String>[
      if (row.toolCount > 0) '${row.toolCount} tool${row.toolCount == 1 ? '' : 's'}',
      if (row.failedCount > 0) '${row.failedCount} failed',
      if (row.thinkingCount > 0) '${row.thinkingCount} thought${row.thinkingCount == 1 ? '' : 's'}',
    ];
    final label = parts.join('  ·  ');
    final dotColor = row.failedCount > 0
        ? p.alarm
        : row.running
        ? p.ok
        : null;
    return Hover(
      onTap: onTap,
      tooltip: 'Inspect ${row.steps.length} step(s)',
      builder: (c, hot, down, focus) => Container(
        height: 30,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: selected
              ? p.tint(p.accent, 0.12)
              : hot
              ? p.raised
              : p.surface,
          borderRadius: BorderRadius.circular(kRadius),
          border: Border.all(
            color: selected
                ? p.accent.withValues(alpha: 0.7)
                : focus
                ? p.accent
                : p.line,
          ),
        ),
        child: Tick(
          builder: (c, now) {
            final d = (row.endedAt ?? now).difference(row.at);
            return Row(
              children: [
                if (dotColor != null) ...[
                  Dot(dotColor, size: 7),
                  const SizedBox(width: 8),
                ] else ...[
                  Icon16(Glyph.chevronRight, color: p.faint, size: 12),
                  const SizedBox(width: 6),
                ],
                Expanded(
                  child: T(
                    label,
                    size: kSmall,
                    color: row.failedCount > 0 ? p.alarm : (selected || hot ? p.fg : p.dim),
                    weight: selected ? FontWeight.w500 : FontWeight.w400,
                  ),
                ),
                const SizedBox(width: 8),
                T(span(d), size: kSmall, color: p.faint, mono: true),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// Side pane or bottom sheet displaying the individual steps of a [RunActivityRow].
class _RunStepsPanel extends StatefulWidget {
  const _RunStepsPanel({
    required this.run,
    required this.onClose,
    this.scrollController,
  });

  final RunActivityRow run;
  final VoidCallback onClose;
  final ScrollController? scrollController;

  @override
  State<_RunStepsPanel> createState() => _RunStepsPanelState();
}

class _RunStepsPanelState extends State<_RunStepsPanel> {
  final Set<String> _open = {};

  @override
  void didUpdateWidget(_RunStepsPanel old) {
    super.didUpdateWidget(old);
    if (old.run.seq != widget.run.seq) {
      _open.clear();
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = pal(context);
    final r = widget.run;
    final parts = <String>[
      if (r.toolCount > 0) '${r.toolCount} tool${r.toolCount == 1 ? '' : 's'}',
      if (r.failedCount > 0) '${r.failedCount} failed',
      if (r.thinkingCount > 0) '${r.thinkingCount} thought${r.thinkingCount == 1 ? '' : 's'}',
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          height: 44,
          padding: const EdgeInsets.fromLTRB(14, 0, 8, 0),
          decoration: BoxDecoration(border: Border(bottom: BorderSide(color: p.line))),
          child: Row(
            children: [
              Expanded(child: T(parts.join('  ·  '), weight: FontWeight.w600, size: kSmall)),
              IconBtn(Glyph.close, tooltip: 'Close', onTap: widget.onClose, size: 26),
            ],
          ),
        ),
        Expanded(
          child: ListView.separated(
            controller: widget.scrollController,
            padding: const EdgeInsets.all(12),
            itemCount: r.steps.length,
            separatorBuilder: (_, _) => const SizedBox(height: 6),
            itemBuilder: (c, i) {
              final step = r.steps[i];
              if (step is ToolRow) {
                final key = 't:${step.seq}';
                return _ToolBody(
                  row: step,
                  open: _open.contains(key),
                  onToggle: () => setState(() {
                    if (!_open.remove(key)) _open.add(key);
                  }),
                );
              }
              if (step is TextRow && step.thinking) {
                final key = 'r:${step.seq}';
                return _Thinking(
                  row: step,
                  open: _open.contains(key),
                  onToggle: () => setState(() {
                    if (!_open.remove(key)) _open.add(key);
                  }),
                );
              }
              return const SizedBox.shrink();
            },
          ),
        ),
      ],
    );
  }
}

/// Reasoning, collapsed to its first line until opened.
class _Thinking extends StatelessWidget {
  const _Thinking({required this.row, required this.open, required this.onToggle});

  final TextRow row;
  final bool open;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final p = pal(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Hover(
          onTap: onToggle,
          builder: (c, hot, down, focus) => Row(children: [
            Icon16(open ? Glyph.chevronDown : Glyph.chevronRight, color: hot ? p.fg : p.faint, size: 13),
            const SizedBox(width: 6),
            T('Thinking', color: hot ? p.fg : p.dim, size: kSmall, weight: FontWeight.w500),
            if (!open) ...[
              const SizedBox(width: 8),
              Expanded(child: Text(row.text.split('\n').first, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: ts(c, color: p.faint, size: kSmall).copyWith(fontStyle: FontStyle.italic))),
            ],
          ]),
        ),
        if (open)
          Container(
            margin: const EdgeInsets.only(top: 6, left: 6),
            padding: const EdgeInsets.only(left: 12),
            decoration: BoxDecoration(border: Border(left: BorderSide(color: p.edge, width: 2))),
            child: Text(row.text,
                style: ts(context, color: p.dim, size: 13, height: 1.55).copyWith(fontStyle: FontStyle.italic)),
          ),
      ],
    );
  }
}

class _ToolBody extends StatelessWidget {
  const _ToolBody({required this.row, required this.open, required this.onToggle});

  final ToolRow row;
  final bool open;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final p = pal(context);
    final r = row;
    final res = r.result;
    final (word, color) = switch (res?.status) {
      null when r.endedAt != null => ('ended', p.faint),
      null => ('running', p.ok),
      ToolStatus.completed => ('ok', p.faint),
      ToolStatus.failed => ('error', p.alarm),
      ToolStatus.declined => ('declined', p.warn),
      ToolStatus.cancelled => ('cancelled', p.warn),
      ToolStatus.unknown => ('?', p.faint),
    };
    final head = Hover(
      onTap: onToggle,
      builder: (c, hot, down, focus) => Container(
        height: 32,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: hot ? p.raised : p.surface,
          borderRadius: open
              ? const BorderRadius.vertical(top: Radius.circular(kRadius))
              : BorderRadius.circular(kRadius),
          border: Border.all(color: focus ? p.accent : p.line),
        ),
        child: Row(
          children: [
            Icon16(open ? Glyph.chevronDown : Glyph.chevronRight, color: p.faint, size: 13),
            const SizedBox(width: 8),
            T(r.call.name, mono: true, weight: FontWeight.w700, size: 12),
            const SizedBox(width: 10),
            Expanded(child: T(r.call.summary, mono: true, color: p.dim, size: 12)),
            const SizedBox(width: 10),
            Tick(builder: (c, now) {
              final d = (r.endedAt ?? now).difference(r.at);
              return Row(mainAxisSize: MainAxisSize.min, children: [
                if (res == null && r.endedAt == null)
                  Pill(word, color: color, dot: true)
                else
                  T(word, color: color, size: kSmall),
                SizedBox(width: 52, child: T(span(d), color: p.faint, size: kSmall, align: TextAlign.right)),
              ]);
            }),
          ],
        ),
      ),
    );
    if (!open) return head;
    Widget block(String label, String text) => Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [
            Label(label),
            if (text.isNotEmpty) ...[const Spacer(), _CopyBtn(text: text)],
          ]),
          const SizedBox(height: 4),
          T(text.isEmpty ? '(none)' : text, mono: true, size: 12, maxLines: null,
              color: text.isEmpty ? p.faint : p.fg),
        ],
      ),
    );
    final out = res == null ? '(running)' : '${res.output}${res.truncated ? '\n(truncated)' : ''}';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        head,
        Container(
          decoration: BoxDecoration(
            color: p.dark ? p.side : p.raised,
            borderRadius: const BorderRadius.vertical(bottom: Radius.circular(kRadius)),
            border: Border(
              left: BorderSide(color: p.line),
              right: BorderSide(color: p.line),
              bottom: BorderSide(color: p.line),
            ),
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 360),
            child: SingleChildScrollView(
              padding: const EdgeInsets.only(bottom: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  block('Input', '${r.input}${r.call.truncated ? '\n(truncated)' : ''}'),
                  block('Output', out),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

String _timeoutCountdown(Duration d) =>
    d.isNegative ? 'timed out' : 'times out in ${span(d)}';

/// An approval with its decision buttons; used inline in a chat and in the queue.
class ApprovalBlock extends StatelessWidget {
  const ApprovalBlock({
    super.key,
    required this.approvalId,
    this.selected = false,
    this.onDenyOverride,
    this.footerOverride,
  });

  final String approvalId;
  final bool selected;
  final VoidCallback? onDenyOverride;
  final Widget? footerOverride;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = pal(context);
    final a = app.state.approval(approvalId);
    if (a == null) return T('Approval $approvalId (gone)', color: p.faint);
    if (a.state != ApprovalState.pending) {
      final (word, color) = switch (a.state) {
        ApprovalState.approved =>
          (a.decision == Decision.allowSession ? 'Approved for session' : 'Approved', p.ok),
        ApprovalState.denied => ('Denied', p.alarm),
        ApprovalState.expired => ('Expired', p.faint),
        ApprovalState.cancelled => ('Cancelled', p.faint),
        ApprovalState.fenced => ('Fenced', p.warn),
        ApprovalState.abandoned => ('Abandoned', p.warn),
        _ => ('Unknown', p.faint),
      };
      return Wrap(
        spacing: 8,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Pill(word, color: color, dot: true),
          Line([
            sp(context, '${a.title} ', weight: FontWeight.w500),
            sp(context, a.summary, color: p.dim),
          ], maxLines: null),
          Line([
            sp(context, a.id, mono: true, color: p.faint, size: 11.5),
            if (a.decidedBy != null) sp(context, '  by ${a.decidedBy!.wire}', color: p.faint, size: kSmall),
            if (a.decidedAt != null) sp(context, '  ${hhmm(a.decidedAt!)}', color: p.faint, size: kSmall),
            if (a.note.isNotEmpty) sp(context, '  ${a.note}', color: p.faint, size: kSmall),
          ], maxLines: null),
        ],
      );
    }
    final panel = Panel(
      accent: p.warn,
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Pill('Needs you', color: p.warn, filled: true),
            const SizedBox(width: 8),
            T(a.kind == ApprovalKind.action ? 'Action' : 'Tool', color: p.dim, size: kSmall),
            const SizedBox(width: 8),
            Flexible(child: T(a.id, mono: true, color: p.faint, size: 11.5)),
          ]),
          const SizedBox(height: 8),
          Line([
            sp(context, '${a.title}  ', weight: FontWeight.w600, mono: true, size: 12.5),
            sp(context, a.summary, mono: true, size: 12.5),
          ], maxLines: null),
          if (a.note.isNotEmpty) ...[
            const SizedBox(height: 6),
            T(a.note, color: p.warn, maxLines: null),
          ],
          if (a.detail.isNotEmpty && a.detail != a.summary) ...[
            const SizedBox(height: 6),
            T(a.detail, color: p.dim, maxLines: null, height: 1.5),
          ],
          const SizedBox(height: 12),
          footerOverride ??
              Tick(builder: (c, now) => Buttons([
                Btn('Approve', kind: BtnKind.approve, glyph: Glyph.check,
                    onTap: () => unawaited(app.act(() => app.hub.decide(a.id, Decision.allowOnce)))),
                if (a.options.contains(Decision.allowSession))
                  Btn('Approve for session',
                      onTap: () => unawaited(app.act(() => app.hub.decide(a.id, Decision.allowSession)))),
                Btn('Deny', kind: BtnKind.danger, glyph: Glyph.close,
                    onTap: onDenyOverride ??
                        () => unawaited(app.act(() => app.hub.decide(a.id, Decision.deny)))),
                T([
                  'Asked ${span(now.difference(a.requestedAt))} ago',
                  if (a.timeoutAt != null) _timeoutCountdown(a.timeoutAt!.difference(now)),
                ].join(', '), color: p.faint, size: kSmall),
              ])),
        ],
      ),
    );
    if (!selected) return panel;
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(kCardRadius),
        border: Border.all(color: p.accent, width: 1.5),
      ),
      child: panel,
    );
  }
}

// ---- markdown --------------------------------------------------------------------------------

/// Assistant prose: paragraphs, headings, lists, quotes, inline code, bold, italics and links,
/// with fenced code blocks in monospace (diffs coloured).
class Markdown extends StatelessWidget {
  const Markdown({super.key, required this.text, this.streaming = false});

  final String text;
  final bool streaming;

  @override
  Widget build(BuildContext context) {
    final p = pal(context);
    final blocks = <Widget>[];
    final body = ts(context, size: kBody, height: 1.6);
    final para = <String>[];
    final heading = RegExp(r'^ {0,3}(#{1,6})\s+(.+?)(?:\s+#+)?$');
    final item = RegExp(r'^(\s*)([-+*]|\d+[.)])\s+(.+)$');
    Widget prose(String s, TextStyle style) =>
        Text.rich(TextSpan(children: _inline(context, s, style)), style: style);
    void flush() {
      if (para.isEmpty) return;
      blocks.add(prose(para.join('\n'), body));
      para.clear();
    }
    final lines = text.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final l = lines[i];
      if (l.trimLeft().startsWith('```')) {
        flush();
        final lang = l.trimLeft().substring(3).trim();
        final code = <String>[];
        i++;
        while (i < lines.length && !lines[i].trimLeft().startsWith('```')) {
          code.add(lines[i]);
          i++;
        }
        blocks.add(CodeBlock(text: code.join('\n'), lang: lang));
        continue;
      }
      if (l.contains('|') && i + 1 < lines.length && _isTableSeparator(lines[i + 1])) {
        final headers = _splitTableRow(l);
        final sepCells = _splitTableRow(lines[i + 1]);
        final cols = headers.length;
        if (cols > 0 && cols == sepCells.length && cols <= _maxTableCols) {
          final aligns = _parseTableAligns(sepCells, cols);
          final dataRows = <List<String>>[];
          var end = i + 2;
          var exceeded = false;
          while (end < lines.length && lines[end].trim().isNotEmpty && lines[end].contains('|')) {
            if (dataRows.length >= _maxTableRows || (dataRows.length + 2) * cols > _maxTableCells) {
              exceeded = true;
              break;
            }
            dataRows.add(_normalizeTableRow(_splitTableRow(lines[end]), cols));
            end++;
          }
          if (!exceeded) {
            flush();
            i = end - 1;
            blocks.add(_MarkdownTable(
              headers: headers,
              aligns: aligns,
              rows: dataRows,
              bodyStyle: body,
            ));
            continue;
          }
        }
      }
      final h = heading.firstMatch(l);
      final li = item.firstMatch(l);
      if (l.trim().isEmpty) {
        flush();
      } else if (h != null) {
        flush();
        blocks.add(prose(h[2]!, body.copyWith(
            fontSize: h[1]!.length <= 2 ? 16 : kBody, fontWeight: FontWeight.w600)));
      } else if (li != null) {
        flush();
        final ordered = !'-+*'.contains(li[2]!);
        blocks.add(Padding(
          padding: EdgeInsets.only(left: 4 + li[1]!.length.clamp(0, 8) * 6.0),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(width: ordered ? 22 : 14, child: Text(ordered ? li[2]! : '•', style: body.copyWith(color: p.faint))),
              Expanded(child: prose(li[3]!, body)),
            ],
          ),
        ));
      } else if (l.trimLeft().startsWith('> ')) {
        flush();
        blocks.add(Container(
          padding: const EdgeInsets.only(left: 12),
          decoration: BoxDecoration(border: Border(left: BorderSide(color: p.edge, width: 2))),
          child: prose(l.trimLeft().substring(2), body.copyWith(color: p.dim)),
        ));
      } else {
        para.add(l);
      }
    }
    flush();
    if (streaming) {
      blocks.add(Container(width: 7, height: 15, color: p.accent));
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < blocks.length; i++)
          Padding(padding: EdgeInsets.only(top: i == 0 ? 0 : 8), child: blocks[i]),
      ],
    );
  }
}

final _inlineRe = RegExp(
  r'\\[\\`*_\[\]()]|`([^`\n]+)`|\[([^\]\n]+)\]\(([^)\n]+)\)|\*\*(.+?)\*\*|__(.+?)__|\*([^*\n]+)\*|(?<![\w])_([^_\n]+)_(?![\w])|(https?://[^\s<>\[\]()"`]+)',
);

String _trimUrlPunct(String raw) {
  var s = raw;
  while (s.isNotEmpty && '.,;:!?'.contains(s[s.length - 1])) {
    s = s.substring(0, s.length - 1);
  }
  return s;
}

InlineSpan _linkSpan(BuildContext c, String label, String href, TextStyle style) {
  final p = pal(c);
  final safe = href.startsWith('http://') || href.startsWith('https://');
  if (!safe) return TextSpan(text: label, style: style.copyWith(color: p.info));
  return WidgetSpan(
    alignment: PlaceholderAlignment.baseline,
    baseline: TextBaseline.alphabetic,
    child: MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: () => unawaited(AppScope.of(c).act(() => openUrl(href))),
        child: Text(
          label,
          style: style.copyWith(
            color: p.info,
            decoration: TextDecoration.underline,
            decorationColor: p.info.withValues(alpha: 0.6),
          ),
        ),
      ),
    ),
  );
}

List<InlineSpan> _inline(BuildContext c, String text, TextStyle style, [int depth = 0]) {
  final p = pal(c);
  if (depth >= 6) return [TextSpan(text: text, style: style)];
  final out = <InlineSpan>[];
  var end = 0;
  for (final m in _inlineRe.allMatches(text)) {
    if (m.start > end) out.add(TextSpan(text: text.substring(end, m.start), style: style));
    if (m[1] != null) {
      out.add(TextSpan(
        text: m[1],
        style: monoStyle(p, size: (style.fontSize ?? kBody) - 1.5, color: p.fg)
            .copyWith(backgroundColor: p.raised),
      ));
    } else if (m[2] != null) {
      out.add(_linkSpan(c, m[2]!, m[3]!, style));
    } else if (m[4] != null || m[5] != null) {
      out.addAll(_inline(c, m[4] ?? m[5]!, style.copyWith(fontWeight: FontWeight.w600), depth + 1));
    } else if (m[6] != null || m[7] != null) {
      out.addAll(_inline(c, m[6] ?? m[7]!, style.copyWith(fontStyle: FontStyle.italic), depth + 1));
    } else if (m[8] != null) {
      final raw = m[8]!;
      final clean = _trimUrlPunct(raw);
      out.add(_linkSpan(c, clean, clean, style));
      if (clean.length < raw.length) {
        out.add(TextSpan(text: raw.substring(clean.length), style: style));
      }
    } else {
      out.add(TextSpan(text: m[0]!.substring(1), style: style));
    }
    end = m.end;
  }
  if (end < text.length) out.add(TextSpan(text: text.substring(end), style: style));
  return out;
}

const _maxTableRows = 100;
const _maxTableCols = 16;
const _maxTableCells = 512;

bool _isTableSeparator(String line) {
  final trimmed = line.trim();
  if (!trimmed.contains('-') || !trimmed.contains('|')) return false;
  final cells = _splitTableRow(trimmed);
  if (cells.isEmpty || cells.length > _maxTableCols) return false;
  final re = RegExp(r'^:?-{3,}:?$');
  return cells.every((c) => re.hasMatch(c));
}

List<String> _splitTableRow(String line) {
  var s = line.trim();
  if (s.startsWith('|')) s = s.substring(1);
  if (s.endsWith('|') && !_isEscapedPipe(s, s.length - 1)) {
    s = s.substring(0, s.length - 1);
  }
  final cells = <String>[];
  final buf = StringBuffer();
  for (var i = 0; i < s.length; i++) {
    final ch = s[i];
    if (ch == '|') {
      if (_isEscapedPipe(s, i)) {
        final cur = buf.toString();
        buf
          ..clear()
          ..write(cur.substring(0, cur.length - 1))
          ..write('|');
        continue;
      }
      cells.add(buf.toString().trim());
      buf.clear();
      continue;
    }
    buf.write(ch);
  }
  cells.add(buf.toString().trim());
  return cells;
}

bool _isEscapedPipe(String s, int pipeIndex) {
  var backslashes = 0;
  var j = pipeIndex - 1;
  while (j >= 0 && s[j] == r'\') {
    backslashes++;
    j--;
  }
  return backslashes.isOdd;
}

List<String> _normalizeTableRow(List<String> row, int cols) {
  if (row.length == cols) return row;
  if (row.length > cols) return row.sublist(0, cols);
  return [...row, for (var i = row.length; i < cols; i++) ''];
}

List<TextAlign> _parseTableAligns(List<String> sepCells, int count) {
  return [
    for (var i = 0; i < count; i++)
      if (i < sepCells.length && sepCells[i].startsWith(':') && sepCells[i].endsWith(':'))
        TextAlign.center
      else if (i < sepCells.length && sepCells[i].endsWith(':'))
        TextAlign.right
      else
        TextAlign.left,
  ];
}

class _MarkdownTable extends StatelessWidget {
  const _MarkdownTable({
    required this.headers,
    required this.aligns,
    required this.rows,
    required this.bodyStyle,
  });

  final List<String> headers;
  final List<TextAlign> aligns;
  final List<List<String>> rows;
  final TextStyle bodyStyle;

  @override
  Widget build(BuildContext context) {
    final p = pal(context);
    final cols = math.max(
      headers.length,
      rows.fold<int>(0, (m, r) => math.max(m, r.length)),
    );
    Widget cell(String text, {required bool header, required int col}) {
      final style = header ? bodyStyle.copyWith(fontWeight: FontWeight.w600, fontSize: 13) : bodyStyle.copyWith(fontSize: 13);
      final align = col < aligns.length ? aligns[col] : TextAlign.left;
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Text.rich(
          TextSpan(children: _inline(context, text, style)),
          style: style,
          textAlign: align,
        ),
      );
    }

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(kRadius),
          border: Border.all(color: p.line),
        ),
        clipBehavior: Clip.antiAlias,
        child: Table(
          defaultColumnWidth: const IntrinsicColumnWidth(),
          border: TableBorder.symmetric(
            inside: BorderSide(color: p.line),
          ),
          children: [
            TableRow(
              decoration: BoxDecoration(color: p.raised),
              children: [
                for (var c = 0; c < cols; c++)
                  cell(c < headers.length ? headers[c] : '', header: true, col: c),
              ],
            ),
            for (final r in rows)
              TableRow(
                children: [
                  for (var c = 0; c < cols; c++)
                    cell(c < r.length ? r[c] : '', header: false, col: c),
                ],
              ),
          ],
        ),
      ),
    );
  }
}

bool _looksLikeDiff(String s) =>
    s.startsWith('--- ') || s.startsWith('diff ') || RegExp(r'^@@ .* @@', multiLine: true).hasMatch(s);

const _codeChunkSize = 64;

const _keywords = <String, Set<String>>{
  'zig': {
    'const', 'var', 'fn', 'pub', 'return', 'if', 'else', 'while', 'for', 'switch',
    'struct', 'enum', 'union', 'error', 'try', 'catch', 'defer', 'errdefer', 'orelse',
    'true', 'false', 'null', 'undefined', 'and', 'or', 'test', 'comptime', 'async',
    'await', 'import', 'break', 'continue', 'unreachable', 'void', 'bool', 'usize',
  },
  'dart': {
    'abstract', 'as', 'assert', 'async', 'await', 'break', 'case', 'catch', 'class',
    'const', 'continue', 'default', 'do', 'else', 'enum', 'extends', 'extension',
    'false', 'final', 'finally', 'for', 'if', 'implements', 'import', 'in', 'is',
    'late', 'mixin', 'new', 'null', 'on', 'override', 'required', 'return', 'sealed',
    'static', 'super', 'switch', 'this', 'throw', 'true', 'try', 'typedef', 'var',
    'void', 'while', 'with',
  },
  'rust': {
    'as', 'async', 'await', 'break', 'const', 'continue', 'crate', 'else', 'enum',
    'false', 'fn', 'for', 'if', 'impl', 'in', 'let', 'loop', 'match', 'mod', 'move',
    'mut', 'pub', 'ref', 'return', 'self', 'Self', 'static', 'struct', 'super',
    'trait', 'true', 'type', 'unsafe', 'use', 'where', 'while',
  },
  'go': {
    'break', 'case', 'chan', 'const', 'continue', 'default', 'defer', 'else',
    'fallthrough', 'for', 'func', 'go', 'goto', 'if', 'import', 'interface', 'map',
    'package', 'range', 'return', 'select', 'struct', 'switch', 'type', 'var',
    'true', 'false', 'nil',
  },
  'js': {
    'async', 'await', 'break', 'case', 'catch', 'class', 'const', 'continue',
    'default', 'delete', 'do', 'else', 'export', 'extends', 'false', 'finally',
    'for', 'function', 'if', 'import', 'in', 'instanceof', 'interface', 'let',
    'new', 'null', 'of', 'return', 'static', 'super', 'switch', 'this', 'throw',
    'true', 'try', 'type', 'typeof', 'undefined', 'var', 'void', 'while', 'yield',
  },
  'py': {
    'and', 'as', 'assert', 'async', 'await', 'break', 'class', 'continue', 'def',
    'del', 'elif', 'else', 'except', 'False', 'finally', 'for', 'from', 'global',
    'if', 'import', 'in', 'is', 'lambda', 'None', 'nonlocal', 'not', 'or', 'pass',
    'raise', 'return', 'True', 'try', 'while', 'with', 'yield',
  },
  'sh': {
    'if', 'then', 'else', 'elif', 'fi', 'for', 'while', 'do', 'done', 'case', 'esac',
    'in', 'function', 'return', 'exit', 'export', 'local', 'true', 'false',
  },
  'json': {'true', 'false', 'null'},
};

String? _normalizeLang(String raw) {
  final l = raw.toLowerCase().trim();
  return switch (l) {
    'zig' => 'zig',
    'dart' => 'dart',
    'rust' || 'rs' => 'rust',
    'go' || 'golang' => 'go',
    'ts' || 'tsx' || 'js' || 'jsx' || 'javascript' || 'typescript' => 'js',
    'py' || 'python' => 'py',
    'sh' || 'bash' || 'zsh' => 'sh',
    'json' => 'json',
    _ => null,
  };
}

final _tokenRe = RegExp(
  r'"(?:\\.|[^"\\])*"|'
  r"'(?:\\.|[^'\\])*'|"
  r'`(?:\\.|[^`\\])*`|'
  r'\b\d+(?:\.\d+)?(?:[eE][+-]?\d+)?\b|'
  r'\b[A-Za-z_][A-Za-z0-9_]*\b',
);

List<TextSpan> _highlightLine(String line, String normLang, TextStyle base, Palette p) {
  final kws = _keywords[normLang];
  if (kws == null) return [TextSpan(text: line.isEmpty ? ' ' : line, style: base)];
  final hashComment = normLang == 'py' || normLang == 'sh';
  final slashComment = normLang != 'py' && normLang != 'sh' && normLang != 'json';
  var commentStart = -1;
  var inSingle = false;
  var inDouble = false;
  for (var i = 0; i < line.length; i++) {
    final ch = line[i];
    if (ch == r'\' && (inSingle || inDouble)) {
      i++;
      continue;
    }
    if (ch == '"' && !inSingle) {
      inDouble = !inDouble;
    } else if (ch == "'" && !inDouble && normLang != 'json') {
      inSingle = !inSingle;
    } else if (!inSingle && !inDouble) {
      if (hashComment && ch == '#') {
        commentStart = i;
        break;
      }
      if (slashComment && ch == '/' && i + 1 < line.length && line[i + 1] == '/') {
        commentStart = i;
        break;
      }
    }
  }
  final codePart = commentStart >= 0 ? line.substring(0, commentStart) : line;
  final commentPart = commentStart >= 0 ? line.substring(commentStart) : '';
  final spans = <TextSpan>[];
  var pos = 0;
  for (final m in _tokenRe.allMatches(codePart)) {
    if (m.start > pos) {
      spans.add(TextSpan(text: codePart.substring(pos, m.start), style: base));
    }
    final tok = m[0]!;
    final first = tok[0];
    if (first == '"' || first == "'" || first == '`') {
      spans.add(TextSpan(text: tok, style: base.copyWith(color: p.ok)));
    } else if (first.codeUnitAt(0) >= 48 && first.codeUnitAt(0) <= 57) {
      spans.add(TextSpan(text: tok, style: base.copyWith(color: p.accent)));
    } else if (kws.contains(tok)) {
      spans.add(TextSpan(text: tok, style: base.copyWith(color: p.info, fontWeight: FontWeight.w500)));
    } else {
      spans.add(TextSpan(text: tok, style: base));
    }
    pos = m.end;
  }
  if (pos < codePart.length) {
    spans.add(TextSpan(text: codePart.substring(pos), style: base));
  }
  if (commentPart.isNotEmpty) {
    spans.add(TextSpan(text: commentPart, style: base.copyWith(color: p.faint)));
  }
  if (spans.isEmpty) return [TextSpan(text: ' ', style: base)];
  return spans;
}

/// Monospace text in a box that scrolls sideways; diffs get additions and deletions coloured,
/// and supported languages get lightweight block-chunked syntax highlighting.
class CodeBlock extends StatefulWidget {
  const CodeBlock({super.key, required this.text, this.lang = ''});

  final String text;
  final String lang;

  @override
  State<CodeBlock> createState() => _CodeBlockState();
}

class _CodeBlockState extends State<CodeBlock> {
  List<String> _lines = const [];
  List<List<String>> _chunks = const [];
  final Map<int, double> _chunkWidths = {};
  double? _cachedMaxWidth;
  TextScaler? _cachedScaler;
  double? _cachedFontSize;
  String? _cachedFontFamily;
  double? _cachedLetterSpacing;

  void _ensureLines() {
    final lines = widget.text.replaceAll('\t', '    ').split('\n');
    final chunks = <List<String>>[];
    for (var i = 0; i < lines.length; i += _codeChunkSize) {
      final end = math.min(i + _codeChunkSize, lines.length);
      chunks.add(lines.sublist(i, end));
    }
    _lines = lines;
    _chunks = chunks;
    _chunkWidths.clear();
    _cachedMaxWidth = null;
  }

  @override
  void initState() {
    super.initState();
    _ensureLines();
  }

  @override
  void didUpdateWidget(CodeBlock old) {
    super.didUpdateWidget(old);
    if (old.text != widget.text) {
      _ensureLines();
    }
  }

  double _measureMaxLineWidth(TextStyle style, TextScaler scaler) {
    if (_cachedMaxWidth != null &&
        _cachedScaler == scaler &&
        _cachedFontSize == style.fontSize &&
        _cachedFontFamily == style.fontFamily &&
        _cachedLetterSpacing == style.letterSpacing) {
      return _cachedMaxWidth!;
    }
    if (_cachedScaler != scaler ||
        _cachedFontSize != style.fontSize ||
        _cachedFontFamily != style.fontFamily ||
        _cachedLetterSpacing != style.letterSpacing) {
      _chunkWidths.clear();
      _cachedScaler = scaler;
      _cachedFontSize = style.fontSize;
      _cachedFontFamily = style.fontFamily;
      _cachedLetterSpacing = style.letterSpacing;
    }
    var maxW = 0.0;
    for (var ci = 0; ci < _chunks.length; ci++) {
      final w = _chunkWidths.putIfAbsent(ci, () {
        var cw = 0.0;
        for (final line in _chunks[ci]) {
          if (line.isEmpty) continue;
          final tp = TextPainter(
            text: TextSpan(text: line, style: style),
            textDirection: TextDirection.ltr,
            textScaler: scaler,
            maxLines: 1,
          )..layout();
          if (tp.width > cw) cw = tp.width;
          tp.dispose();
        }
        return cw;
      });
      if (w > maxW) maxW = w;
    }
    _cachedMaxWidth = maxW;
    return maxW;
  }

  @override
  Widget build(BuildContext context) {
    final p = pal(context);
    final diff = widget.lang == 'diff' || _looksLikeDiff(widget.text);
    final normLang = diff ? null : _normalizeLang(widget.lang);
    final base = monoStyle(p, size: 12.5, height: 1.55);
    final textScaler = MediaQuery.textScalerOf(context);

    Widget lineWidget(String l) {
      Color? fg;
      Color? bg;
      if (diff) {
        if (l.startsWith('+++') || l.startsWith('---')) {
          fg = p.faint;
        } else if (l.startsWith('@@')) {
          fg = p.info;
        } else if (l.startsWith('+')) {
          fg = p.ok;
          bg = p.tint(p.ok, 0.10);
        } else if (l.startsWith('-')) {
          fg = p.alarm;
          bg = p.tint(p.alarm, 0.10);
        }
        return Container(
          color: bg,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Text(l.isEmpty ? ' ' : l, softWrap: false, style: fg == null ? base : base.copyWith(color: fg)),
        );
      }
      if (normLang != null) {
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Text.rich(
            TextSpan(children: _highlightLine(l, normLang, base, p)),
            softWrap: false,
            style: base,
          ),
        );
      }
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Text(l.isEmpty ? ' ' : l, softWrap: false, style: base),
      );
    }

    Widget chunkWidget(List<String> chunk) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [for (final l in chunk) lineWidget(l)],
    );

    final virtualize = _lines.length > 128;
    return Container(
      decoration: BoxDecoration(
        color: p.dark ? p.side : p.raised,
        borderRadius: BorderRadius.circular(kRadius),
        border: Border.all(color: p.line),
      ),
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 8, 6),
            child: Row(children: [
              if (widget.lang.isNotEmpty) Label(widget.lang),
              const Spacer(),
              _CopyBtn(text: widget.text),
            ]),
          ),
          LayoutBuilder(
            builder: (c, box) {
              if (virtualize) {
                final measured = _measureMaxLineWidth(base, textScaler);
                final contentWidth = math.max(box.maxWidth, measured + 32);
                return SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: SizedBox(
                    width: contentWidth,
                    height: 520,
                    child: ListView.builder(
                      itemCount: _chunks.length,
                      itemBuilder: (c, i) => chunkWidget(_chunks[i]),
                    ),
                  ),
                );
              }
              return SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: ConstrainedBox(
                  constraints: BoxConstraints(minWidth: box.maxWidth),
                  child: IntrinsicWidth(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [for (final ch in _chunks) chunkWidget(ch)],
                    ),
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}

class _CopyBtn extends StatefulWidget {
  const _CopyBtn({required this.text});

  final String text;

  @override
  State<_CopyBtn> createState() => _CopyBtnState();
}

class _CopyBtnState extends State<_CopyBtn> {
  bool _copied = false;
  Timer? _timer;

  void _copy() {
    unawaited(Clipboard.setData(ClipboardData(text: widget.text)));
    _timer?.cancel();
    setState(() => _copied = true);
    _timer = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = pal(context);
    return SelectionContainer.disabled(
      child: Hover(
        onTap: _copy,
        tooltip: _copied ? 'Copied' : 'Copy',
        builder: (c, hot, down, focus) => Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: hot ? p.hover : null,
            borderRadius: BorderRadius.circular(4),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon16(_copied ? Glyph.check : Glyph.copy,
                  color: _copied ? p.ok : (hot ? p.fg : p.faint), size: 12),
              const SizedBox(width: 4),
              T(_copied ? 'Copied' : 'Copy',
                  size: 11.5, color: _copied ? p.ok : (hot ? p.fg : p.faint)),
            ],
          ),
        ),
      ),
    );
  }
}
