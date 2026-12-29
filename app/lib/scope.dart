import 'dart:async';

import 'package:flutter/widgets.dart';

import 'hub.dart';
import 'api/api.g.dart';

enum Screen { envoy, sleeves, approvals, nodes, previews, extensions, quota, events, settings, sleeve, node, hub }

/// Per-sleeve composer draft state, revisioned so async send completion never clobbers newer text.
final class DraftEntry {
  const DraftEntry({this.text = '', this.revision = 0, this.busy = false});

  final String text;
  final int revision;
  final bool busy;

  DraftEntry copyWith({String? text, int? revision, bool? busy}) => DraftEntry(
    text: text ?? this.text,
    revision: revision ?? this.revision,
    busy: busy ?? this.busy,
  );
}

/// App-level store for per-sleeve composer drafts and serialized send/interrupt guards.
class DraftStore extends ChangeNotifier {
  final Map<String, DraftEntry> _entries = {};

  DraftEntry entryFor(String sleeveId) => _entries[sleeveId] ?? const DraftEntry();

  void setText(String sleeveId, String text) {
    final cur = entryFor(sleeveId);
    if (cur.text == text) return;
    _entries[sleeveId] = cur.copyWith(text: text, revision: cur.revision + 1);
    notifyListeners();
  }

  void restoreWithdrawn(String sleeveId, List<QueuedMessage> withdrawn) {
    if (withdrawn.isEmpty) return;
    final restored = withdrawn.map((m) => m.text).join('\n\n');
    final cur = entryFor(sleeveId);
    final combined = cur.text.trim().isEmpty ? restored : '$restored\n\n${cur.text}';
    _entries[sleeveId] = cur.copyWith(text: combined, revision: cur.revision + 1);
    notifyListeners();
  }

  bool beginOp(String sleeveId) {
    final cur = entryFor(sleeveId);
    if (cur.busy) return false;
    _entries[sleeveId] = cur.copyWith(busy: true);
    notifyListeners();
    return true;
  }

  void endOp(String sleeveId) {
    final cur = _entries[sleeveId];
    if (cur == null || !cur.busy) return;
    _entries[sleeveId] = cur.copyWith(busy: false);
    notifyListeners();
  }

  bool clearIfUnchanged(String sleeveId, int capturedRevision) {
    final cur = _entries[sleeveId];
    if (cur == null || cur.revision != capturedRevision) return false;
    _entries[sleeveId] = cur.copyWith(text: '', revision: cur.revision + 1);
    notifyListeners();
    return true;
  }
}

final class _PendingDeny {
  _PendingDeny({required this.deadline, required this.timer});

  final DateTime deadline;
  final Timer timer;
}

/// App-level controller for 5-second undoable approval denials owned by [Shell].
class PendingDenyController extends ChangeNotifier {
  PendingDenyController({required this.onFire});

  final void Function(String approvalId) onFire;
  final Map<String, _PendingDeny> _items = {};

  bool isPending(String approvalId) => _items.containsKey(approvalId);

  DateTime? deadlineFor(String approvalId) => _items[approvalId]?.deadline;

  int? remainingSeconds(String approvalId, DateTime now) {
    final d = _items[approvalId]?.deadline;
    if (d == null) return null;
    final ms = d.difference(now).inMilliseconds;
    if (ms <= 0) return 0;
    return (ms / 1000).ceil().clamp(1, 5);
  }

  void schedule(String approvalId, {Duration delay = const Duration(seconds: 5)}) {
    _items.remove(approvalId)?.timer.cancel();
    final deadline = DateTime.now().add(delay);
    final timer = Timer(delay, () {
      if (_items.remove(approvalId) == null) return;
      notifyListeners();
      onFire(approvalId);
    });
    _items[approvalId] = _PendingDeny(deadline: deadline, timer: timer);
    notifyListeners();
  }

  void cancel(String approvalId) {
    final removed = _items.remove(approvalId);
    if (removed == null) return;
    removed.timer.cancel();
    notifyListeners();
  }

  void reconcile(HubState state) {
    final stale = <String>[];
    for (final id in _items.keys) {
      final a = state.approvals.where((x) => x.id == id).firstOrNull;
      if (a == null || a.state != ApprovalState.pending) stale.add(id);
    }
    if (stale.isEmpty) return;
    for (final id in stale) {
      _items.remove(id)?.timer.cancel();
    }
    notifyListeners();
  }

  @override
  void dispose() {
    for (final item in _items.values) {
      item.timer.cancel();
    }
    _items.clear();
    super.dispose();
  }
}

/// What every screen reaches for: the hub, navigation and the message line.
class AppScope extends InheritedWidget {
  const AppScope({
    super.key,
    required this.hub,
    required this.state,
    required this.connected,
    this.hubError,
    required this.go,
    required this.openSleeve,
    required this.openNode,
    this.openPreview,
    required this.say,
    required this.dark,
    required this.setDark,
    required this.hubUrl,
    required this.hubToken,
    required this.connect,
    required this.pair,
    this.drafts,
    this.pendingDenies,
    required super.child,
  });

  final HubClient hub;
  final HubState state;
  final bool connected;
  final String? hubError;
  final void Function(Screen) go;
  final void Function(String sleeveId) openSleeve;
  final void Function(String nodeId) openNode;
  final void Function(String previewId)? openPreview;
  final void Function(String text, {Level level}) say;
  final bool dark;
  final void Function(bool) setDark;

  /// The hub the app talks to; empty means the scripted FakeHub.
  final String hubUrl;
  final String hubToken;
  final void Function(String url, String token) connect;

  /// Trades a code from `protectorate device add` for this device's token; the device's name.
  final Future<String> Function(String code, {String? url}) pair;

  /// App-level composer drafts and undoable approval deny timers (owned by Shell).
  final DraftStore? drafts;
  final PendingDenyController? pendingDenies;

  static AppScope of(BuildContext context) {
    final s = context.dependOnInheritedWidgetOfExactType<AppScope>();
    assert(s != null, 'no AppScope above this widget');
    return s!;
  }

  /// Runs a hub action and puts its failure on the message line.
  Future<void> act(Future<void> Function() f, {String? done}) async {
    try {
      await f();
      if (done != null) say(done);
    } catch (e) {
      say(e is StateError ? e.message : '$e', level: Level.alarm);
    }
  }

  @override
  bool updateShouldNotify(AppScope old) =>
      old.state != state ||
      old.dark != dark ||
      old.hub != hub ||
      old.hubUrl != hubUrl ||
      old.hubToken != hubToken ||
      old.connected != connected ||
      old.hubError != hubError ||
      old.drafts != drafts ||
      old.pendingDenies != pendingDenies ||
      old.openPreview != openPreview;
}
