import 'dart:async';
import 'dart:collection';
import 'dart:math';

import 'api/api.g.dart';
import 'hub.dart';

/// A hub over the generated [HubApi]: the events WebSocket keeps [state] current and reconnects
/// after a drop, starting again from the snapshot the hub sends first; actions are API calls. Transcripts load with `GetTranscript`
/// when first asked for and then follow the stream's `entry` messages.
class RealHub implements HubClient {
  RealHub(this.url, {String? token})
    : _api = HubApi(Uri.parse(url), token: token) {
    unawaited(_run());
  }

  final String url;
  final HubApi _api;

  HubState _state = HubState(
    seq: 0,
    hub: HubInfo(
      name: '-',
      version: '-',
      startedAt: DateTime.fromMillisecondsSinceEpoch(0),
    ),
  );
  int? _seq;
  int? _savedSeq;
  HubState? _pendingState;
  bool _catchingUp = false;
  bool _reloadTranscripts = false;
  final List<(String, ChatEntry)> _pendingEntries = [];
  bool _connected = false;
  bool _closed = false;
  int _backoff = 1;
  String? _lastError;
  StreamSubscription<HubStreamMessage>? _sub;
  Completer<void>? _drop;
  Timer? _flush;
  final _states = StreamController<HubState>.broadcast();
  final Map<String, _Tx> _tx = {};

  @override
  String get label => _connected
      ? url
      : '$url offline${_lastError == null ? '' : ' ($_lastError)'}';

  @override
  bool get connected => _connected;

  @override
  String? get lastError => _lastError;

  @override
  HubState get state => _state;

  @override
  Stream<HubState> get states => _states.stream;

  @override
  void close() {
    _closed = true;
    _flush?.cancel();
    unawaited(_sub?.cancel());
    _finish();
    unawaited(_states.close());
    for (final t in _tx.values) {
      t.close();
    }
  }

  // ---- the event stream ----------------------------------------------------------------------

  Future<void> _run() async {
    while (!_closed) {
      _beginCatchup();
      _reloadTranscripts = true;
      final prevErr = _lastError;
      final drop = _drop = Completer<void>();
      _sub = _api
          .events()
          .listen(
            _onMessage,
            onError: (Object e) {
              _lastError = _short(e);
              _finish();
            },
            onDone: _finish,
            cancelOnError: true,
          );
      await drop.future;
      await _sub?.cancel();
      _sub = null;
      if (_closed) return;
      if (_catchingUp) {
        _seq = _savedSeq;
        _pendingState = null;
        _pendingEntries.clear();
        _reloadTranscripts = false;
        _catchingUp = false;
      }
      if (_connected || _lastError != prevErr) {
        _connected = false;
        _changed();
      }
      await Future<void>.delayed(Duration(seconds: _backoff));
      _backoff = min(_backoff * 2, 30);
    }
  }

  void _finish() {
    final d = _drop;
    if (d != null && !d.isCompleted) d.complete();
  }

  static String _short(Object e) {
    final s = '$e';
    return s.length > 80 ? '${s.substring(0, 80)}...' : s;
  }

  void _beginCatchup() {
    if (_catchingUp) return;
    _catchingUp = true;
    _savedSeq = _seq;
    _pendingState = _state;
    _flush?.cancel();
    _flush = null;
    for (final t in _tx.values) {
      t.flush?.cancel();
      t.flush = null;
    }
  }

  void _setState(HubState state) {
    if (_catchingUp) {
      _pendingState = state;
    } else {
      _state = state;
    }
  }

  void _onMessage(HubStreamMessage m) {
    if (m is HubStreamMessageSnapshot && !_catchingUp) _beginCatchup();
    if (m is HubStreamMessageLive) {
      if (m.seq > (_seq ?? -1)) _seq = m.seq;
      _state = _pendingState ?? _state;
      _pendingState = null;
      _catchingUp = false;
      for (final (sleeveId, entry) in _pendingEntries) {
        _tx[sleeveId]?.add(entry);
      }
      _pendingEntries.clear();
      for (final MapEntry(:key, :value) in _tx.entries) {
        if (_reloadTranscripts) {
          value.loaded = false;
          value.error = null;
          if (value.loading) {
            value.reload = true;
          } else if (value.ctl.hasListener) {
            unawaited(_load(key, value));
          }
        }
        if (value.ctl.hasListener) _emitTx(key, value);
      }
      _reloadTranscripts = false;
      _connected = true;
      _lastError = null;
      _backoff = 1;
      _changed();
      return;
    }
    _backoff = 1;
    if (m.seq > (_seq ?? -1)) _seq = m.seq;
    final s = _pendingState ?? _state;
    switch (m) {
      case HubStreamMessageSnapshot(:final state):
        _setState(state);
        _seq = state.seq;
        _pendingEntries.clear();
        _reloadTranscripts = true;
      case HubStreamMessageLive():
        throw StateError('live handled above');
      case HubStreamMessageWorkspace(:final workspace):
        _setState(
          _copy(
            s,
            workspaces: _upsert(
              s.workspaces,
              workspace,
              (x) => x.id == workspace.id,
            ),
          ),
        );
      case HubStreamMessageSleeve(:final sleeve):
        _setState(
          _copy(
            s,
            sleeves: _upsert(s.sleeves, sleeve, (x) => x.id == sleeve.id),
          ),
        );
      case HubStreamMessageSleeveRemoved(:final id):
        _setState(
          _copy(
            s,
            sleeves: [
              for (final x in s.sleeves)
                if (x.id != id) x,
            ],
          ),
        );
        _tx.remove(id)?.close();
      case HubStreamMessageEntry(:final sleeveId, :final entry):
        final t = _tx[sleeveId];
        if (t != null) {
          if (_catchingUp) {
            _pendingEntries.add((sleeveId, entry));
          } else {
            t.add(entry, capture: t.loading);
            _emitTx(sleeveId, t);
          }
        }
        return;
      case HubStreamMessageApproval(:final approval):
        _setState(
          _copy(
            s,
            approvals: _upsert(
              s.approvals,
              approval,
              (x) => x.id == approval.id,
            ),
          ),
        );
      case HubStreamMessageHub(:final hub):
        _setState(_copy(s, hub: hub));
      case HubStreamMessageNode(:final node):
        _setState(
          _copy(s, nodes: _upsert(s.nodes, node, (x) => x.id == node.id)),
        );
      case HubStreamMessageNodeRemoved(:final id):
        _setState(
          _copy(
            s,
            nodes: [
              for (final x in s.nodes)
                if (x.id != id) x,
            ],
          ),
        );
      case HubStreamMessageJob(:final job):
        _setState(_copy(s, jobs: _upsert(s.jobs, job, (x) => x.id == job.id)));
      case HubStreamMessageQuota(:final quota):
        _setState(
          _copy(
            s,
            quotas: _upsert(
              s.quotas,
              quota,
              (x) => x.subscription == quota.subscription,
            ),
          ),
        );
      case HubStreamMessageEvent(:final event):
        final events = _upsert(s.events, event, (x) => x.seq == event.seq);
        _setState(
          _copy(
            s,
            events: events.length > 500
                ? events.sublist(events.length - 500)
                : events,
          ),
        );
      case HubStreamMessagePreview(:final preview):
        _setState(
          _copy(
            s,
            previews: _upsert(s.previews, preview, (x) => x.id == preview.id),
          ),
        );
      case HubStreamMessagePreviewRemoved(:final id):
        _setState(
          _copy(
            s,
            previews: [
              for (final x in s.previews)
                if (x.id != id) x,
            ],
          ),
        );
      case HubStreamMessageUnknown():
        return;
    }
    _changed();
  }

  static List<T> _upsert<T>(List<T> xs, T x, bool Function(T) same) {
    final i = xs.indexWhere(same);
    return i < 0 ? [...xs, x] : ([...xs]..[i] = x);
  }

  static HubState _copy(
    HubState s, {
    HubInfo? hub,
    List<Workspace>? workspaces,
    List<Sleeve>? sleeves,
    List<Approval>? approvals,
    List<Node>? nodes,
    List<Job>? jobs,
    List<Quota>? quotas,
    List<HubEvent>? events,
    List<Preview>? previews,
    List<DiscoveredPort>? discoveredPorts,
  }) => HubState(
    seq: s.seq,
    hub: hub ?? s.hub,
    workspaces: workspaces ?? s.workspaces,
    sleeves: sleeves ?? s.sleeves,
    approvals: approvals ?? s.approvals,
    nodes: nodes ?? s.nodes,
    jobs: jobs ?? s.jobs,
    quotas: quotas ?? s.quotas,
    events: events ?? s.events,
    previews: previews ?? s.previews,
    discoveredPorts: discoveredPorts ?? s.discoveredPorts,
  );

  /// Coalesces bursts into one state per 50 ms.
  void _changed() {
    if (_closed || _catchingUp) return;
    _flush ??= Timer(const Duration(milliseconds: 50), () {
      _flush = null;
      if (!_closed) _states.add(_state);
    });
  }

  // ---- transcripts ---------------------------------------------------------------------------

  _Tx _txFor(String sleeveId) => _tx.putIfAbsent(sleeveId, _Tx.new);

  @override
  Transcript transcript(String sleeveId) => transcriptSnapshot(sleeveId).transcript;

  @override
  Stream<Transcript> transcripts(String sleeveId) =>
      transcriptSnapshots(sleeveId).map((s) => s.transcript);

  @override
  TranscriptSnapshot transcriptSnapshot(String sleeveId) {
    final t = _txFor(sleeveId);
    if (!t.loaded && !t.loading && t.error == null) {
      unawaited(_load(sleeveId, t));
    }
    return t.snapshot(sleeveId);
  }

  @override
  Stream<TranscriptSnapshot> transcriptSnapshots(String sleeveId) =>
      _txFor(sleeveId).ctl.stream;

  @override
  void retryTranscript(String sleeveId) {
    final t = _txFor(sleeveId);
    t.error = null;
    t.loaded = false;
    if (t.loading) {
      t.reload = true;
    } else {
      unawaited(_load(sleeveId, t));
    }
    _emitTx(sleeveId, t);
  }

  Future<void> _load(String sleeveId, _Tx t) async {
    if (t.loading || t.ctl.isClosed || _closed) return;
    t.loading = true;
    t.error = null;
    t.buffered = [];
    try {
      final r = await _api.getTranscript(
        GetTranscriptRequest(sleeveId: sleeveId, limit: _Tx.keep),
      );
      if (t.ctl.isClosed || _closed) return;
      final live = t.buffered;
      t.buffered = null;
      t.entries.clear();
      for (final e in r.entries) {
        t.add(e);
      }
      final maxSeq = t.entries.isEmpty ? -1 : t.entries.lastKey()!;
      if (live != null) {
        for (final e in live) {
          if (e.seq > maxSeq) t.add(e);
        }
      }
      t.trim();
      t.loaded = true;
      t.error = null;
    } on Object catch (e) {
      t.buffered = null;
      t.loaded = false;
      t.error = _short(e);
      if (!_connected) {
        _lastError = t.error;
        _changed();
      }
    } finally {
      t.loading = false;
      final needReload = t.reload;
      t.reload = false;
      if (!t.ctl.isClosed && !_closed) {
        _emitTx(sleeveId, t);
        if (needReload && t.ctl.hasListener) {
          unawaited(_load(sleeveId, t));
        }
      }
    }
  }

  void _emitTx(String sleeveId, _Tx t) {
    t.flush ??= Timer(const Duration(milliseconds: 50), () {
      t.flush = null;
      if (!t.ctl.isClosed) t.ctl.add(t.snapshot(sleeveId));
    });
  }

  // ---- actions -------------------------------------------------------------------------------

  @override
  Future<void> send(
    String sleeveId,
    String text, {
    Delivery delivery = Delivery.queue,
    bool supersede = false,
  }) => _api.sendMessage(
    SendMessageRequest(
      sleeveId: sleeveId,
      text: text,
      delivery: delivery,
      supersede: supersede,
    ),
  );

  @override
  Future<Sleeve> spawnSleeve(SpawnSleeveRequest req) async {
    final s = await _api.spawnSleeve(req);
    final cur = _pendingState ?? _state;
    _setState(_copy(cur, sleeves: _upsert(cur.sleeves, s, (x) => x.id == s.id)));
    _changed();
    return s;
  }

  @override
  Future<void> start(String sleeveId, {Harness? target}) =>
      _api.startSleeve(StartSleeveRequest(sleeveId: sleeveId, target: target));

  @override
  Future<List<QueuedMessage>> interrupt(String sleeveId, {bool withdrawQueued = false}) async {
    final res = await _api.interrupt(
      InterruptRequest(sleeveId: sleeveId, withdrawQueued: withdrawQueued),
    );
    return res.withdrawn;
  }

  @override
  Future<List<QueuedMessage>> dropQueued(String sleeveId) async {
    final res = await _api.dropQueued(SleeveRef(sleeveId: sleeveId));
    return res.messages;
  }

  @override
  Future<void> stop(String sleeveId) =>
      _api.stopSleeve(SleeveRef(sleeveId: sleeveId));

  @override
  Future<void> removeSleeve(String sleeveId) async {
    final res = await _api.removeSleeve(SleeveRef(sleeveId: sleeveId));
    if (res.approvalId == null) {
      final cur = _pendingState ?? _state;
      _setState(_copy(cur, sleeves: cur.sleeves.where((s) => s.id != sleeveId).toList()));
      _tx.remove(sleeveId)?.close();
      _changed();
    }
  }

  @override
  Future<ModelCatalog> listModels(Harness harness) =>
      _api.listModels(ModelCatalogRequest(harness: harness));

  @override
  Future<void> resleeve(ResleeveRequest req) => _api.resleeve(req);

  @override
  Future<void> decide(String approvalId, Decision decision) =>
      _api.decide(DecideRequest(approvalId: approvalId, decision: decision));

  @override
  Future<void> removeNode(String nodeId) async {
    await _api.removeNode(RemoveNodeRequest(nodeId: nodeId));
    final cur = _pendingState ?? _state;
    _setState(_copy(cur, nodes: cur.nodes.where((n) => n.id != nodeId).toList()));
    _changed();
  }

  @override
  Future<JobLog> getJobLog(String jobId, {int offset = 0, int? limit}) =>
      _api.getJobLog(GetJobLogRequest(jobId: jobId, offset: offset, limit: limit));

  @override
  Future<Job> cancelJob(String jobId) async {
    final j = await _api.cancelJob(JobRef(jobId: jobId));
    final cur = _pendingState ?? _state;
    _setState(_copy(cur, jobs: _upsert(cur.jobs, j, (x) => x.id == j.id)));
    _changed();
    return j;
  }

  @override
  Future<PreviewList> refreshPreviews() async {
    final res = await _api.listPreviews();
    final cur = _pendingState ?? _state;
    _setState(_copy(cur, previews: res.previews, discoveredPorts: res.discovered));
    _changed();
    return res;
  }

  @override
  Future<PreviewHealthList> checkPreviews({String? name}) =>
      _api.checkPreviews(CheckPreviewsRequest(name: name));

  @override
  Future<Preview> startPreview(StartPreviewRequest req) async {
    final p = await _api.startPreview(req);
    final cur = _pendingState ?? _state;
    _setState(_copy(cur, previews: _upsert(cur.previews, p, (x) => x.id == p.id)));
    _changed();
    return p;
  }

  @override
  Future<Preview> registerPreview(RegisterPreviewRequest req) async {
    final p = await _api.registerPreview(req);
    final cur = _pendingState ?? _state;
    _setState(_copy(cur, previews: _upsert(cur.previews, p, (x) => x.id == p.id)));
    _changed();
    return p;
  }

  @override
  Future<void> stopPreview(String idOrName) async {
    await _api.stopPreview(PreviewRef(idOrName: idOrName));
    final cur = _pendingState ?? _state;
    _setState(_copy(
      cur,
      previews: cur.previews.where((p) => p.id != idOrName && p.name != idOrName).toList(),
    ));
    _changed();
  }

  @override
  Future<HubPruneResult> hubPrune({bool dryRun = false, bool compactHistory = true}) =>
      _api.hubPrune(HubPruneRequest(dryRun: dryRun, compactHistory: compactHistory));

  @override
  Future<ExtensionList> listExtensions() => _api.listExtensions();

  @override
  Future<ExtensionInfo> installExtension(InstallExtensionRequest req) =>
      _api.installExtension(req);

  @override
  Future<void> removeExtension(String name) async {
    await _api.removeExtension(ExtensionRef(name: name));
  }

  @override
  Future<RunExtensionResult> runExtension(String name, {Object? input}) =>
      _api.runExtension(RunExtensionRequest(name: name, input: input));

  @override
  Future<SleeveDiff> getSleeveDiff(String sleeveId, {bool statOnly = false}) =>
      _api.getSleeveDiff(SleeveDiffRequest(sleeveId: sleeveId, statOnly: statOnly));

  @override
  Future<RebuildHistoryResult> rebuildHistory() => _api.rebuildHistory();

  @override
  Future<TerminalStatus> takeoverTerminal(
    String sleeveId, {
    int cols = 120,
    int rows = 36,
    bool shell = false,
    bool replace = false,
  }) => _api.takeoverTerminal(
    TakeoverRequest(
      sleeveId: sleeveId,
      cols: cols,
      rows: rows,
      shell: shell,
      replace: replace,
    ),
  );

  @override
  Future<TerminalChunk> readTerminal(
    String sleeveId, {
    int offset = 0,
    int maxBytes = 65536,
    int waitMs = 1000,
  }) => _api.readTerminal(
    ReadTerminalRequest(
      sleeveId: sleeveId,
      offset: offset,
      maxBytes: maxBytes,
      waitMs: waitMs,
    ),
  );

  @override
  Future<void> writeTerminal(String sleeveId, String dataB64) async {
    await _api.writeTerminal(WriteTerminalRequest(sleeveId: sleeveId, dataB64: dataB64));
  }

  @override
  Future<void> resizeTerminal(String sleeveId, int cols, int rows) async {
    await _api.resizeTerminal(ResizeTerminalRequest(sleeveId: sleeveId, cols: cols, rows: rows));
  }

  @override
  Future<void> closeTerminal(String sleeveId, {bool resumeHeadless = false}) async {
    await _api.closeTerminal(
      CloseTerminalRequest(sleeveId: sleeveId, resumeHeadless: resumeHeadless),
    );
  }

  @override
  Future<void> markEventsRead() async {
    final cur = _pendingState ?? _state;
    final events = cur.events;
    if (!events.any((e) => !e.read)) return;
    final upTo = events.map((e) => e.seq).reduce(max);
    await _api.markEventsRead(MarkEventsReadRequest(upToSeq: upTo));
    final nextCur = _pendingState ?? _state;
    final updated = [
      for (final e in nextCur.events)
        if (e.seq <= upTo && !e.read)
          HubEvent(
            seq: e.seq,
            at: e.at,
            kind: e.kind,
            source: e.source,
            target: e.target,
            text: e.text,
            read: true,
            level: e.level,
          )
        else
          e,
    ];
    _setState(_copy(nextCur, events: updated));
    _changed();
  }
}

/// One sleeve's transcript by seq. A delta shares the seq of its block's whole entry, so it
/// joins the delta before it and gives way to the whole entry.
class _Tx {
  static const keep = 2000;

  final entries = SplayTreeMap<int, ChatEntry>();
  final ctl = StreamController<TranscriptSnapshot>.broadcast();
  bool loading = false;
  bool loaded = false;
  bool reload = false;
  String? error;
  List<ChatEntry>? buffered;
  Timer? flush;

  void add(ChatEntry e, {bool capture = false}) {
    if (capture) buffered?.add(e);
    final old = entries[e.seq];
    entries[e.seq] = old == null ? e : _merge(old, e);
    trim();
  }

  void trim() {
    while (entries.length > keep) {
      entries.remove(entries.firstKey());
    }
  }

  static ChatEntry _merge(ChatEntry old, ChatEntry e) {
    final (a, b) = (old.entry, e.entry);
    final Entry? joined = switch ((a, b)) {
      (EntryAssistantText(delta: true), EntryAssistantText(delta: true)) =>
        EntryAssistantText(
          id: (b as EntryAssistantText).id,
          text: (a as EntryAssistantText).text + b.text,
          delta: true,
        ),
      (EntryReasoning(delta: true), EntryReasoning(delta: true)) =>
        EntryReasoning(
          id: (b as EntryReasoning).id,
          text: (a as EntryReasoning).text + b.text,
          delta: true,
        ),
      (EntryAssistantText(delta: false), EntryAssistantText(delta: true)) => a,
      (EntryReasoning(delta: false), EntryReasoning(delta: true)) => a,
      _ => null,
    };
    if (joined == null) return e;
    return ChatEntry(
      seq: e.seq,
      g: e.g,
      turn: e.turn,
      at: old.at,
      entry: joined,
    );
  }

  void close() {
    flush?.cancel();
    unawaited(ctl.close());
  }

  TranscriptSnapshot snapshot(String sleeveId) => TranscriptSnapshot(
    transcript: Transcript(
      sleeveId: sleeveId,
      entries: List.unmodifiable(entries.values),
    ),
    loading: loading,
    error: error,
  );
}
