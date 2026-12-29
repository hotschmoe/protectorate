import 'api/api.g.dart';

/// This build's version: the git tag, passed by the Makefile as `--dart-define`.
const kVersion = String.fromEnvironment('PROTECTORATE_VERSION', defaultValue: 'dev');

/// Transcript entries along with load/error status for UI rendering and retry.
class TranscriptSnapshot {
  const TranscriptSnapshot({
    required this.transcript,
    this.loading = false,
    this.error,
  });

  final Transcript transcript;
  final bool loading;
  final String? error;
}

/// What the app needs from a hub: state as streams, actions as futures. Each action maps onto one
/// hub API method (`POST /api/<Method>`); the streams onto `GET /api/events`.
abstract class HubClient {
  /// Where the client points and whether it is connected or a scripted stand-in.
  String get label;

  /// False while a real hub is unreachable.
  bool get connected;

  /// The last connection or RPC error reported by the client, if any.
  String? get lastError;

  HubState get state;
  Stream<HubState> get states;

  /// The transcript as known now; [transcripts] brings each change.
  Transcript transcript(String sleeveId);
  Stream<Transcript> transcripts(String sleeveId);

  /// The transcript with loading/error metadata; [transcriptSnapshots] brings each change.
  TranscriptSnapshot transcriptSnapshot(String sleeveId);
  Stream<TranscriptSnapshot> transcriptSnapshots(String sleeveId);
  void retryTranscript(String sleeveId);

  Future<void> send(
    String sleeveId,
    String text, {
    Delivery delivery = Delivery.queue,
    bool supersede = false,
  });
  Future<Sleeve> spawnSleeve(SpawnSleeveRequest req);
  Future<ModelCatalog> listModels(Harness harness);
  Future<void> start(String sleeveId, {Harness? target});
  Future<List<QueuedMessage>> interrupt(String sleeveId, {bool withdrawQueued = false});
  Future<List<QueuedMessage>> dropQueued(String sleeveId);
  Future<void> stop(String sleeveId);
  Future<void> removeSleeve(String sleeveId);
  Future<void> resleeve(ResleeveRequest req);
  Future<void> decide(String approvalId, Decision decision);
  Future<void> removeNode(String nodeId);
  Future<JobLog> getJobLog(String jobId, {int offset = 0, int? limit});
  Future<Job> cancelJob(String jobId);
  Future<PreviewList> refreshPreviews();
  Future<PreviewHealthList> checkPreviews({String? name});
  Future<Preview> startPreview(StartPreviewRequest req);
  Future<Preview> registerPreview(RegisterPreviewRequest req);
  Future<void> stopPreview(String idOrName);
  Future<HubPruneResult> hubPrune({bool dryRun = false, bool compactHistory = true});
  Future<ExtensionList> listExtensions();
  Future<ExtensionInfo> installExtension(InstallExtensionRequest req);
  Future<void> removeExtension(String name);
  Future<RunExtensionResult> runExtension(String name, {Object? input});
  Future<SleeveDiff> getSleeveDiff(String sleeveId, {bool statOnly = false});
  Future<RebuildHistoryResult> rebuildHistory();
  Future<TerminalStatus> takeoverTerminal(
    String sleeveId, {
    int cols = 120,
    int rows = 36,
    bool shell = false,
    bool replace = false,
  });
  Future<TerminalChunk> readTerminal(
    String sleeveId, {
    int offset = 0,
    int maxBytes = 65536,
    int waitMs = 1000,
  });
  Future<void> writeTerminal(String sleeveId, String dataB64);
  Future<void> resizeTerminal(String sleeveId, int cols, int rows);
  Future<void> closeTerminal(String sleeveId, {bool resumeHeadless = false});
  Future<void> markEventsRead();

  void close();
}
