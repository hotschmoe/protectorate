import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../chat.dart';
import '../api/api.g.dart';
import '../derived.dart';
import '../icons.dart';
import '../scope.dart';
import '../theme.dart';
import '../widgets.dart';

/// Everything pending, from every sleeve and Envoy, oldest first; recent decisions below.
class ApprovalsScreen extends StatefulWidget {
  const ApprovalsScreen({super.key});

  @override
  State<ApprovalsScreen> createState() => _ApprovalsScreenState();
}

class _ApprovalsScreenState extends State<ApprovalsScreen> {
  final _focusNode = FocusNode();
  bool _showAll = false;
  String? _selectedId;
  PendingDenyController? _fallbackDenies;

  @override
  void dispose() {
    _fallbackDenies?.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  PendingDenyController _deniesFor(AppScope app) {
    final shared = app.pendingDenies;
    if (shared != null) return shared;
    return _fallbackDenies ??= PendingDenyController(
      onFire: (id) {
        if (!mounted) return;
        final scope = AppScope.of(context);
        final a = scope.state.approval(id);
        if (a == null || a.state != ApprovalState.pending) return;
        unawaited(scope.act(
          () => scope.hub.decide(id, Decision.deny),
          done: 'Denied $id',
        ));
      },
    );
  }

  String? _resolveSelectedId(List<Approval> pending) {
    if (pending.isEmpty) return null;
    if (_selectedId != null && pending.any((a) => a.id == _selectedId)) {
      return _selectedId;
    }
    return pending.first.id;
  }

  void _startDeny(AppScope app, String id) {
    final a = app.state.approval(id);
    if (a == null || a.state != ApprovalState.pending) return;
    _deniesFor(app).schedule(id);
  }

  void _undoDeny(AppScope app, String id) {
    _deniesFor(app).cancel(id);
  }

  KeyEventResult _handleKey(AppScope app, List<Approval> pending, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (!_focusNode.hasPrimaryFocus) return KeyEventResult.ignored;
    final kb = HardwareKeyboard.instance;
    if (kb.isControlPressed || kb.isMetaPressed || kb.isAltPressed) {
      return KeyEventResult.ignored;
    }
    if (pending.isEmpty) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final activeId = _resolveSelectedId(pending);
    if (activeId == null) return KeyEventResult.ignored;
    final idx = pending.indexWhere((a) => a.id == activeId);
    if (idx < 0) return KeyEventResult.ignored;
    if (key == LogicalKeyboardKey.arrowDown || key == LogicalKeyboardKey.keyJ) {
      final nextIdx = (idx + 1).clamp(0, pending.length - 1);
      setState(() => _selectedId = pending[nextIdx].id);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp || key == LogicalKeyboardKey.keyK) {
      final nextIdx = (idx - 1).clamp(0, pending.length - 1);
      setState(() => _selectedId = pending[nextIdx].id);
      return KeyEventResult.handled;
    }
    final live = app.state.approval(activeId);
    if (live == null || live.state != ApprovalState.pending) {
      return KeyEventResult.ignored;
    }
    final denies = _deniesFor(app);
    if (key == LogicalKeyboardKey.keyA || key == LogicalKeyboardKey.enter) {
      if (denies.isPending(live.id)) return KeyEventResult.ignored;
      unawaited(app.act(
        () => app.hub.decide(live.id, Decision.allowOnce),
        done: 'Approved ${live.id}',
      ));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyD) {
      if (!denies.isPending(live.id)) {
        _startDeny(app, live.id);
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = pal(context);
    final denies = _deniesFor(app);
    final pending = app.state.pending..sort((a, b) => a.requestedAt.compareTo(b.requestedAt));
    final activeId = _resolveSelectedId(pending);
    final done = app.state.approvals.where((a) => a.state != ApprovalState.pending).toList()
      ..sort((a, b) => (b.decidedAt ?? b.requestedAt).compareTo(a.decidedAt ?? a.requestedAt));
    final visibleDone = _showAll ? done : done.take(20).toList();
    return Focus(
      focusNode: _focusNode,
      autofocus: true,
      onKeyEvent: (_, event) => _handleKey(app, pending, event),
      child: ListenableBuilder(
        listenable: denies,
        builder: (context, _) => Align(
          alignment: Alignment.topLeft,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 900),
            child: ListView(
              padding: const EdgeInsets.symmetric(vertical: 20),
              children: [
                if (pending.isEmpty)
                  const EmptyState('Nothing needs you', glyph: Glyph.approvals,
                      detail: 'Approvals from Envoy and the sleeves show up here and in their chats.')
                else
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: T(
                      'j/k or arrows to select  ·  a/Enter to approve  ·  d to deny (5s undo)',
                      color: p.faint,
                      size: kSmall,
                    ),
                  ),
                for (final a in pending)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _From(a: a),
                        const SizedBox(height: 6),
                        ApprovalBlock(
                          approvalId: a.id,
                          selected: a.id == activeId,
                          onDenyOverride: () => _startDeny(app, a.id),
                          footerOverride: denies.isPending(a.id)
                              ? Tick(
                                  builder: (c, now) {
                                    final secs = denies.remainingSeconds(a.id, now) ?? 0;
                                    return Buttons([
                                      T(
                                        secs > 0 ? 'Denying in ${secs}s...' : 'Denying...',
                                        color: p.alarm,
                                        weight: FontWeight.w500,
                                      ),
                                      Btn(
                                        'Undo',
                                        dense: true,
                                        kind: BtnKind.secondary,
                                        onTap: () => _undoDeny(app, a.id),
                                      ),
                                    ]);
                                  },
                                )
                              : null,
                        ),
                      ],
                    ),
                  ),
                Section('Recent decisions', trailing: T('${done.length}', color: p.faint, size: kSmall)),
                if (done.isEmpty) const EmptyState('No decisions yet', compact: true),
                for (final a in visibleDone)
                  Container(
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    decoration: BoxDecoration(border: Border(top: BorderSide(color: p.line))),
                    child: ApprovalBlock(approvalId: a.id),
                  ),
                if (done.length > 20)
                  Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Btn(
                        _showAll ? 'Show recent 20' : 'Show all (${done.length})',
                        dense: true,
                        kind: BtnKind.ghost,
                        onTap: () => setState(() => _showAll = !_showAll),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _From extends StatelessWidget {
  const _From({required this.a});

  final Approval a;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = pal(context);
    final s = app.state.sleeve(a.sleeveId);
    final name = s?.name ?? a.sleeveId;
    return Row(children: [
      T('From', color: p.faint, size: kSmall),
      const SizedBox(width: 6),
      Hover(
        onTap: s == null
            ? null
            : () => s.role == SleeveRole.envoy ? app.go(Screen.envoy) : app.openSleeve(s.id),
        tooltip: s == null ? null : 'Open $name',
        builder: (c, hot, down, focus) => Text(name,
            style: ts(c, color: p.info, size: kSmall, weight: FontWeight.w500).copyWith(
                decoration: hot ? TextDecoration.underline : null, decorationColor: p.info)),
      ),
      const SizedBox(width: 6),
      T('at ${hhmm(a.requestedAt)}', color: p.faint, size: kSmall),
    ]);
  }
}
