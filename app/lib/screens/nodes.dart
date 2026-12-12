import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../api/api.g.dart';
import '../derived.dart';
import '../icons.dart';
import '../local.dart';
import '../scope.dart';
import '../theme.dart';
import '../widgets.dart';

(String, Color) presenceWord(Palette p, Presence pr) {
  final idle = pr.idleSecs == null ? '' : ' ${span(Duration(seconds: pr.idleSecs!))}';
  return switch (pr.state) {
    PresenceState.present => ('Present$idle', p.accent),
    PresenceState.away => ('Away$idle', p.ok),
    PresenceState.unknown => ('Unknown', p.faint),
  };
}

(String, Color) onlineWord(Palette p, Node n, DateTime now) => n.online
    ? ('Online', p.ok)
    : ('Offline ${span(now.difference(n.lastSeen))}', p.alarm);

String gpuShort(Inventory? inventory) {
  final gpus = inventory?.gpus ?? const <Gpu>[];
  if (gpus.isEmpty) return '-';
  final g = gpus.first;
  final vram = g.vramBytes == null ? '' : ' ${bytes(g.vramBytes)}';
  return '${g.name.replaceFirst('NVIDIA GeForce ', '').replaceFirst('Graphics ', '')}$vram';
}

int nodeOrder(Node a, Node b) => a.name.compareTo(b.name);

double? cpuLoad(Node n) {
  final c = n.sample?.cpuPct;
  return n.online && c != null ? c / 100 : null;
}

class NodesScreen extends StatelessWidget {
  const NodesScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = pal(context);
    final phone = Look.of(context).phone;
    final nodes = [...app.state.nodes]..sort(nodeOrder);
    if (phone) {
      return Tick(builder: (c, now) => ListView.separated(
        padding: const EdgeInsets.only(bottom: 16),
        itemCount: nodes.length + 1,
        separatorBuilder: (c, i) => const SizedBox(height: 8),
        itemBuilder: (c, i) => _PhoneNodeCard(node: i == 0 ? null : nodes[i - 1], now: now),
      ));
    }
    return Wide(
      min: 1060,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TableHead([
              const Expanded(child: Text('Name')),
              headCell('Arch', 70),
              headCell('OS', 80),
              headCell('CPU', 48, right: true),
              headCell('RAM', 64, right: true),
              const SizedBox(width: 20),
              headCell('GPU', 170),
              headCell('Disk /', 140),
              const SizedBox(width: 16),
              headCell('Load', 140),
              const SizedBox(width: 16),
              headCell('Presence', 110),
              headCell('State', 110),
            ]),
            Expanded(
              child: Tick(builder: (c, now) => ListView.builder(
                itemCount: nodes.length + 1,
                itemBuilder: (c, i) {
                  final n = i == 0 ? null : nodes[i - 1];
                  final online = n?.online ?? app.connected;
                  final (pw, pc) = n == null ? ('-', p.faint) : presenceWord(p, n.presence);
                  final (ow, oc) = n == null
                      ? (online ? 'Online' : 'Offline', online ? p.ok : p.alarm)
                      : onlineWord(p, n, now);
                  final inv = n == null ? app.state.hub.inventory : n.inventory;
                  final sample = n == null ? app.state.hub.sample : n.sample;
                  return ListRow(
                    height: 44,
                    onTap: () => n == null ? app.go(Screen.hub) : app.openNode(n.id),
                    children: [
                      Expanded(child: Row(children: [
                        Dot(online ? p.ok : p.alarm),
                        const SizedBox(width: 10),
                        Flexible(child: T(n?.name ?? 'hub', weight: FontWeight.w500,
                            color: n == null ? p.accent : null)),
                      ])),
                      Cell(70, child: T(inv?.arch ?? '-', mono: true, size: 12, color: p.dim)),
                      Cell(80, child: T(inv?.os ?? '-', color: p.dim)),
                      Cell(48, right: true, child: T(inv == null ? '-' : '${inv.cpuCount}', color: p.dim)),
                      Cell(64, right: true, child: T(inv == null ? '-' : bytes(inv.ramBytes), color: p.dim)),
                      const SizedBox(width: 20),
                      Cell(170, child: T(gpuShort(inv), color: p.dim)),
                      Cell(140, child: Meter(
                          inv == null || inv.disks.isEmpty ? null : inv.disks.first.usedFraction, width: 90)),
                      const SizedBox(width: 16),
                      Cell(140, child: Meter(online && sample?.cpuPct != null
                          ? sample!.cpuPct! / 100 : null, width: 90)),
                      const SizedBox(width: 16),
                      Cell(110, child: T(pw, color: pc)),
                      Cell(110, child: Align(alignment: Alignment.centerLeft,
                          child: Pill(
                            n != null && n.quarantined != null && n.quarantined!.isNotEmpty
                                ? 'Quarantined'
                                : (n != null && n.error != null && n.error!.isNotEmpty && online
                                    ? 'Error'
                                    : (online ? ow : 'Offline')),
                            color: (n != null && ((n.quarantined != null && n.quarantined!.isNotEmpty) || (n.error != null && n.error!.isNotEmpty)))
                                ? p.alarm
                                : oc,
                            dot: true,
                          ))),
                    ],
                  );
                },
              )),
            ),
          ],
        ),
      ),
    );
  }
}

class _PhoneNodeCard extends StatelessWidget {
  const _PhoneNodeCard({required this.node, required this.now});

  final Node? node;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = pal(context);
    final n = node;
    final online = n?.online ?? app.connected;
    final inv = n == null ? app.state.hub.inventory : n.inventory;
    final sample = n == null ? app.state.hub.sample : n.sample;
    final (pw, pc) = n == null ? ('-', p.faint) : presenceWord(p, n.presence);
    final (ow, oc) = n == null
        ? (online ? 'Online' : 'Offline', online ? p.ok : p.alarm)
        : (n.quarantined != null && n.quarantined!.isNotEmpty
            ? ('Quarantined', p.alarm)
            : (n.error != null && n.error!.isNotEmpty && online
                ? ('Error', p.alarm)
                : onlineWord(p, n, now)));
    return Hover(
      onTap: () => n == null ? app.go(Screen.hub) : app.openNode(n.id),
      builder: (c, hot, down, focus) => Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: hot ? p.raised : p.surface,
          borderRadius: BorderRadius.circular(kCardRadius),
          border: Border.all(color: p.line),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            Dot(online ? p.ok : p.alarm),
            const SizedBox(width: 8),
            Expanded(child: Line([
              sp(context, n?.name ?? 'hub', weight: FontWeight.w500,
                  color: n == null ? p.accent : null),
              sp(context, '  ${inv?.arch ?? '-'} ${inv?.os ?? ''}', color: p.faint, size: kSmall),
            ])),
            T(ow, color: oc, size: kSmall),
          ]),
          const SizedBox(height: 10),
          Row(children: [
            const SizedBox(width: 40, child: Label('Load')),
            Expanded(child: Meter(online && sample?.cpuPct != null
                ? sample!.cpuPct! / 100 : null, width: null)),
            const SizedBox(width: 16),
            T(pw, color: pc, size: kSmall),
          ]),
        ]),
      ),
    );
  }
}

/// Nodes beside Envoy's chat: name, load and presence.
class NodesMini extends StatelessWidget {
  const NodesMini({super.key});

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = pal(context);
    final nodes = [...app.state.nodes]..sort(nodeOrder);
    if (nodes.isEmpty) return const EmptyState('No nodes', compact: true);
    return Tick(builder: (c, now) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final n in nodes)
          Hover(
            onTap: () => app.openNode(n.id),
            builder: (c, hot, down, focus) => Container(
              height: 28,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              decoration: BoxDecoration(
                color: hot ? p.hover : null,
                borderRadius: BorderRadius.circular(kRadius),
              ),
              child: Row(children: [
                Dot(n.online ? p.ok : p.alarm, size: 6),
                const SizedBox(width: 8),
                Expanded(child: T(n.name, color: hot ? p.fg : p.dim)),
                if (n.online) ...[
                  Meter(cpuLoad(n), width: 48),
                  const SizedBox(width: 8),
                  SizedBox(width: 56, child: T(presenceWord(p, n.presence).$1.split(' ').first,
                      color: presenceWord(p, n.presence).$2, size: kSmall)),
                ] else
                  T('Offline ${span(now.difference(n.lastSeen))}', color: p.alarm, size: kSmall),
              ]),
            ),
          ),
      ],
    ));
  }
}

class NodeDetail extends StatefulWidget {
  const NodeDetail({super.key, this.nodeId});

  final String? nodeId;

  @override
  State<NodeDetail> createState() => _NodeDetailState();
}

class _NodeDetailState extends State<NodeDetail> {
  bool _confirmRemove = false;

  @override
  void didUpdateWidget(NodeDetail old) {
    super.didUpdateWidget(old);
    if (old.nodeId != widget.nodeId) _confirmRemove = false;
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = pal(context);
    final phone = Look.of(context).phone;
    final nodeId = widget.nodeId;
    final n = nodeId == null ? null : app.state.node(nodeId);
    if (nodeId != null && n == null) return EmptyState('No node $nodeId', glyph: Glyph.nodes);
    final inv = n == null ? app.state.hub.inventory : n.inventory;
    final current = n == null ? app.state.hub.sample : n.sample;
    final online = n?.online ?? app.hub.connected;
    final jobs = app.state.jobs.where((j) => n != null && j.nodeId == n.id).toList()
      ..sort((a, b) => b.queuedAt.compareTo(a.queuedAt));
    return Tick(builder: (c, now) {
      final (ow, oc) = n == null
          ? (online ? 'Online' : 'Offline', online ? p.ok : p.alarm)
          : onlineWord(p, n, now);
      final inventory = Panel(
        title: 'Inventory',
        trailing: inv == null ? null : T('collected ${span(now.difference(inv.collectedAt))} ago',
            color: p.faint, size: kSmall),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (inv == null)
            const EmptyState('No inventory yet', compact: true)
          else ...[
            KV('Host', T('${inv.hostname}   ${inv.os} ${inv.osVersion}', maxLines: 2)),
            KV('Arch', T(inv.arch, mono: true, size: 12.5)),
            KV('CPU', T('${inv.cpuModel}, ${inv.cpuCount} threads', maxLines: 2)),
            KV('Memory', T(bytes(inv.ramBytes))),
          ],
          KV(n == null ? 'Hub' : 'Node', T(n?.nodeVersion ?? app.state.hub.version,
              mono: true, size: 12.5, color: p.dim)),
          KV('State', T(ow, color: oc)),
          if (n != null && n.quarantined != null && n.quarantined!.isNotEmpty)
            KV('Quarantined', T(n.quarantined!, color: p.alarm, maxLines: 3)),
          if (n != null && n.error != null && n.error!.isNotEmpty)
            KV('Error', T(n.error!, color: p.alarm, maxLines: 3)),
        ]),
      );
      final sample = Panel(
        title: 'Now',
        child: current == null || !online
            ? const EmptyState('No current sample', compact: true)
            : Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                KV('CPU', Meter(current.cpuPct == null ? null : current.cpuPct! / 100, width: 160)),
                KV('Load 1m', T(current.load1?.toStringAsFixed(2) ?? '-')),
                KV('Memory', Wrap(spacing: 12, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  Meter(current.memAvailBytes == null || inv == null || inv.ramBytes <= 0
                      ? null : 1 - current.memAvailBytes! / inv.ramBytes, width: 160),
                  T('${bytes(current.memAvailBytes)} free of ${bytes(inv?.ramBytes)}', color: p.dim),
                ])),
                KV('Swap used', T(bytes(current.swapUsedBytes), color: p.dim)),
              ]),
      );
      final presence = n == null ? null : Panel(
        title: 'Presence',
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          KV('State', T(presenceWord(p, n.presence).$1, color: presenceWord(p, n.presence).$2)),
          KV('Locked', T(n.presence.locked == null ? 'unknown' : (n.presence.locked! ? 'yes' : 'no'))),
          KV('Source', T(n.presence.source.isEmpty ? '-' : n.presence.source, mono: true, size: 12.5)),
          KV('Jobs', T(_nodeJobsLabel(n), color: _nodeJobsColor(p, n.jobs), maxLines: 3)),
        ]),
      );
      final disks = Panel(
        title: 'Disks',
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (inv == null || inv.disks.isEmpty) const EmptyState('No disks reported', compact: true),
          for (final d in inv?.disks ?? const <Disk>[])
            KV(d.mount, Wrap(spacing: 12, crossAxisAlignment: WrapCrossAlignment.center, children: [
              Meter(d.usedFraction, width: 160),
              T('${bytes(d.freeBytes)} free of ${bytes(d.sizeBytes)}', color: p.dim),
            ])),
        ]),
      );
      final gpus = Panel(
        title: 'GPUs',
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (inv == null || inv.gpus.isEmpty) const EmptyState('None', compact: true),
          for (final g in inv?.gpus ?? const <Gpu>[])
            KV(g.driver.isEmpty ? '-' : g.driver.split(' ').first, Line([
              sp(context, g.name),
              if (g.vramBytes != null) sp(context, '   ${bytes(g.vramBytes)} VRAM', color: p.dim),
              if (g.utilPct != null && online) sp(context, '   ${g.utilPct!.round()}% busy', color: p.dim),
            ], maxLines: 2)),
        ]),
      );
      final tools = Panel(
        title: 'Toolchains',
        child: (inv?.toolchains ?? const <Toolchain>[]).isEmpty
            ? const EmptyState('None reported', compact: true)
            : Wrap(spacing: 8, runSpacing: 8, children: [
                for (final t in inv!.toolchains)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: p.raised,
                      borderRadius: BorderRadius.circular(kRadius),
                    ),
                    child: Line([
                      sp(context, t.name, size: kSmall, weight: FontWeight.w500),
                      sp(context, ' ${t.version}', color: p.dim, mono: true, size: 11.5),
                    ]),
                  ),
              ]),
      );
      final jobsPanel = Panel(
        title: 'Recent jobs',
        trailing: T('${jobs.length}', color: p.faint, size: kSmall),
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (jobs.isEmpty) const EmptyState('No jobs on this node', compact: true),
          for (final j in jobs)
            _JobRow(
              job: j,
              now: now,
              onTap: () => unawaited(_showJobDetailDialog(context, app, j)),
            ),
        ]),
      );
      Widget pair(Widget a, Widget b) => phone
          ? Column(children: [a, const SizedBox(height: 12), b])
          : IntrinsicHeight(
              child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Expanded(child: a),
                const SizedBox(width: 12),
                Expanded(child: b),
              ]),
            );
      final removePanel = n == null ? null : Panel(
        title: 'Danger zone',
        child: _confirmRemove
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  T('Remove ${n.name} (${n.id})? It will need a new join token to reconnect.',
                      color: p.alarm, maxLines: 2),
                  const SizedBox(height: 10),
                  Buttons([
                    Btn('Remove ${n.name}', kind: BtnKind.danger, glyph: Glyph.close, onTap: () {
                      final id = n.id;
                      final name = n.name;
                      unawaited(app.act(() async {
                        await app.hub.removeNode(id);
                        app.go(Screen.nodes);
                      }, done: 'Removed $name'));
                    }),
                    Btn('Cancel', onTap: () => setState(() => _confirmRemove = false)),
                  ]),
                ],
              )
            : Row(
                children: [
                  Expanded(child: T('Remove this node from the hub.', color: p.dim, maxLines: 2)),
                  const SizedBox(width: 12),
                  Btn('Remove node', kind: BtnKind.danger, glyph: Glyph.close,
                      onTap: () => setState(() => _confirmRemove = true)),
                ],
              ),
      );
      final nodePreviews = app.state.previews.where((pr) => pr.nodeId == nodeId).toList();
      final nodePorts = app.state.discoveredPorts.where((dp) => dp.nodeId == nodeId).toList();
      final portsPanel = (nodePreviews.isEmpty && nodePorts.isEmpty)
          ? null
          : Panel(
              title: 'Served previews & ports (${nodePreviews.length + nodePorts.length})',
              trailing: Btn('All previews', dense: true, onTap: () => app.go(Screen.previews)),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final pr in nodePreviews)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Row(
                        children: [
                          Dot(pr.alive ? p.ok : p.alarm, size: 7),
                          const SizedBox(width: 8),
                          T(pr.name, weight: FontWeight.w500),
                          const SizedBox(width: 8),
                          Expanded(
                            child: MouseRegion(
                              cursor: SystemMouseCursors.click,
                              child: GestureDetector(
                                onTap: () => unawaited(app.act(() => openUrl(pr.url))),
                                child: T(pr.url, mono: true, size: kSmall, color: p.info),
                              ),
                            ),
                          ),
                          Btn('Open', dense: true, glyph: Glyph.external, onTap: () => unawaited(app.act(() => openUrl(pr.url)))),
                        ],
                      ),
                    ),
                  for (final dp in nodePorts)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Row(
                        children: [
                          Dot(p.warn, size: 7),
                          const SizedBox(width: 8),
                          T(':${dp.port}', mono: true, weight: FontWeight.w500),
                          if (dp.process.isNotEmpty) ...[
                            const SizedBox(width: 6),
                            Pill(dp.process, color: p.dim),
                          ],
                          const SizedBox(width: 8),
                          Expanded(
                            child: MouseRegion(
                              cursor: SystemMouseCursors.click,
                              child: GestureDetector(
                                onTap: () => unawaited(app.act(() => openUrl(dp.url))),
                                child: T(dp.url, mono: true, size: kSmall, color: p.info),
                              ),
                            ),
                          ),
                          Btn('Open', dense: true, glyph: Glyph.external, onTap: () => unawaited(app.act(() => openUrl(dp.url)))),
                        ],
                      ),
                    ),
                ],
              ),
            );
      return ListView(
        padding: const EdgeInsets.symmetric(vertical: 20),
        children: [
          pair(inventory, sample),
          const SizedBox(height: 12),
          if (presence != null) pair(presence, disks) else disks,
          const SizedBox(height: 12),
          pair(gpus, tools),
          if (portsPanel != null) ...[const SizedBox(height: 12), portsPanel],
          if (n != null) ...[const SizedBox(height: 12), jobsPanel],
          if (removePanel != null) ...[const SizedBox(height: 12), removePanel],
        ],
      );
    });
  }
}

String _nodeJobsLabel(Node n) {
  final base = switch (n.jobs) {
    NodeJobs.any => 'any (takes all jobs)',
    NodeJobs.owner => 'owner (owner-requested jobs only)',
    NodeJobs.none => 'none (refuses jobs)',
    NodeJobs.unknown => 'unknown',
  };
  final note = n.jobsNote;
  if (note != null && note.isNotEmpty) return '$base - $note';
  return base;
}

Color _nodeJobsColor(Palette p, NodeJobs jobs) => switch (jobs) {
  NodeJobs.any => p.ok,
  NodeJobs.owner => p.info,
  NodeJobs.none => p.warn,
  NodeJobs.unknown => p.dim,
};

bool _jobInFlight(JobState state) => switch (state) {
  JobState.queued ||
  JobState.submitting ||
  JobState.submitUncertain ||
  JobState.running ||
  JobState.collecting => true,
  _ => false,
};

(String, Color) _jobBadge(Palette p, JobState state) {
  final color = switch (state) {
    JobState.succeeded => p.ok,
    JobState.failed || JobState.lost || JobState.abandoned => p.alarm,
    JobState.running || JobState.collecting => p.ok,
    JobState.submitUncertain || JobState.cancelling => p.warn,
    _ => p.faint,
  };
  final word = switch (state) {
    JobState.submitUncertain => 'Submit?',
    _ => cap(state.wire),
  };
  return (word, color);
}

Future<void> _showJobDetailDialog(BuildContext context, AppScope app, Job job) {
  final look = Look.of(context);
  return showDialog<void>(
    context: context,
    builder: (ctx) => Look(
      p: look.p,
      phone: look.phone,
      child: _JobDetailDialog(app: app, initialJob: job),
    ),
  );
}

class _JobDetailDialog extends StatefulWidget {
  const _JobDetailDialog({required this.app, required this.initialJob});

  final AppScope app;
  final Job initialJob;

  @override
  State<_JobDetailDialog> createState() => _JobDetailDialogState();
}

class _JobDetailDialogState extends State<_JobDetailDialog> {
  JobLog? _log;
  String? _logError;
  bool _loadingLog = true;
  bool _cancelling = false;

  @override
  void initState() {
    super.initState();
    unawaited(_loadLog());
  }

  Future<void> _loadLog() async {
    setState(() {
      _loadingLog = true;
      _logError = null;
    });
    try {
      final log = await widget.app.hub.getJobLog(widget.initialJob.id);
      if (mounted) {
        setState(() {
          _log = log;
          _loadingLog = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _logError = e is StateError ? e.message : '$e';
          _loadingLog = false;
        });
      }
    }
  }

  Future<void> _cancel(Job j) async {
    if (_cancelling) return;
    setState(() => _cancelling = true);
    try {
      await widget.app.act(() => widget.app.hub.cancelJob(j.id), done: 'Cancelling ${j.id}');
    } finally {
      if (mounted) setState(() => _cancelling = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = pal(context);
    return StreamBuilder<HubState>(
      stream: widget.app.hub.states,
      initialData: widget.app.hub.state,
      builder: (context, snapshot) {
        final state = snapshot.data ?? widget.app.hub.state;
        final j = state.jobs.where((x) => x.id == widget.initialJob.id).firstOrNull ?? widget.initialJob;
        final (word, color) = _jobBadge(p, j.state);
        final inFlight = _jobInFlight(j.state);
        final start = j.startedAt;
        final end = j.endedAt;
        final dur = start == null ? '-' : span((end ?? DateTime.now()).difference(start));
        return Center(
          child: Material(
            color: Colors.transparent,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 680, maxHeight: 680),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Panel(
                  title: 'Job ${j.id}',
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Pill(word, color: color, dot: true),
                      const SizedBox(width: 8),
                      IconBtn(Glyph.close, tooltip: 'Close', onTap: () => Navigator.of(context).pop()),
                    ],
                  ),
                  child: Flexible(
                    child: SingleChildScrollView(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          KV('Command', T(j.command, mono: true, size: 12, maxLines: 4)),
                          KV('Requested by', T('${j.requestedBy}  (attempt ${j.attempt})', color: p.dim)),
                          KV('Duration', T(
                            '$dur${j.exitCode == null ? '' : '  (exit ${j.exitCode})'}',
                            color: p.dim,
                          )),
                          if (j.cwd != null && j.cwd!.isNotEmpty)
                            KV('Working dir', T(j.cwd!, mono: true, size: 12, color: p.dim, maxLines: 2)),
                          if (j.heldReason != null && j.heldReason!.isNotEmpty)
                            KV('Held reason', T(j.heldReason!, color: p.warn, maxLines: 3)),
                          if (j.error != null && j.error!.isNotEmpty)
                            KV('Error', T(j.error!, color: p.alarm, maxLines: 4)),
                          if (j.artifacts.isNotEmpty)
                            KV(
                              'Artifacts',
                              Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  for (final a in j.artifacts)
                                    T(
                                      [
                                        a.path,
                                        if (a.sizeBytes != null) bytes(a.sizeBytes),
                                        if (a.sha256 != null && a.sha256!.isNotEmpty)
                                          a.sha256!.length > 12 ? a.sha256!.substring(0, 12) : a.sha256!,
                                      ].join('  '),
                                      mono: true,
                                      size: 12,
                                      color: p.dim,
                                      maxLines: 2,
                                    ),
                                ],
                              ),
                            ),
                          const SizedBox(height: 6),
                          Row(
                            children: [
                              const Label('Log'),
                              const Spacer(),
                              if (_log != null && _log!.text.isNotEmpty)
                                IconBtn(
                                  Glyph.copy,
                                  tooltip: 'Copy log',
                                  onTap: () {
                                    unawaited(Clipboard.setData(ClipboardData(text: _log!.text)));
                                    widget.app.say('Copied job log');
                                  },
                                ),
                              Btn(
                                _loadingLog ? 'Loading...' : 'Refresh',
                                dense: true,
                                onTap: _loadingLog ? null : () => unawaited(_loadLog()),
                              ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          Container(
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: p.dark ? p.side : p.raised,
                              borderRadius: BorderRadius.circular(kRadius),
                              border: Border.all(color: p.line),
                            ),
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxHeight: 280),
                              child: SingleChildScrollView(
                                child: _loadingLog && _log == null
                                    ? T('Loading log...', color: p.faint, size: kSmall)
                                    : _logError != null
                                        ? Row(
                                            children: [
                                              Expanded(
                                                child: T(
                                                  'Could not load log: $_logError',
                                                  color: p.alarm,
                                                  size: kSmall,
                                                  maxLines: 3,
                                                ),
                                              ),
                                              const SizedBox(width: 8),
                                              Btn('Retry', dense: true, onTap: () => unawaited(_loadLog())),
                                            ],
                                          )
                                        : T(
                                            (_log?.text ?? '').isEmpty ? '(no log output)' : _log!.text,
                                            mono: true,
                                            size: 12,
                                            maxLines: null,
                                            color: (_log?.text ?? '').isEmpty ? p.faint : p.fg,
                                          ),
                              ),
                            ),
                          ),
                          const SizedBox(height: 14),
                          Buttons([
                            if (inFlight)
                              Btn(
                                _cancelling ? 'Cancelling...' : 'Cancel job',
                                kind: BtnKind.danger,
                                glyph: Glyph.interrupt,
                                onTap: _cancelling ? null : () => unawaited(_cancel(j)),
                              ),
                            Btn('Close', kind: BtnKind.ghost, onTap: () => Navigator.of(context).pop()),
                          ]),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _JobRow extends StatelessWidget {
  const _JobRow({required this.job, required this.now, required this.onTap});

  final Job job;
  final DateTime now;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = pal(context);
    final j = job;
    final (word, color) = _jobBadge(p, j.state);
    final start = j.startedAt;
    final dur = start == null ? '-' : span((j.endedAt ?? now).difference(start));
    final phone = Look.of(context).phone;
    return Hover(
      onTap: onTap,
      builder: (c, hot, down, focus) => Container(
        height: 34,
        padding: const EdgeInsets.symmetric(horizontal: 6),
        decoration: BoxDecoration(
          color: down ? p.press : hot ? p.hover : null,
          border: Border(top: BorderSide(color: p.line.withValues(alpha: 0.6))),
        ),
        child: Row(children: [
          SizedBox(width: 70, child: T(j.id, mono: true, size: 12, color: p.dim)),
          SizedBox(width: 100, child: Align(alignment: Alignment.centerLeft,
              child: Pill(word, color: color, dot: true))),
          Expanded(child: T(j.command, mono: true, size: 12)),
          if (!phone) SizedBox(width: 120, child: T(j.requestedBy, color: p.dim, size: kSmall)),
          SizedBox(width: 48, child: T(j.exitCode == null ? '' : 'rc ${j.exitCode}', color: p.dim,
              size: kSmall, align: TextAlign.right)),
          SizedBox(width: 64, child: T(dur, color: p.dim, size: kSmall, align: TextAlign.right)),
          if (!phone)
            SizedBox(width: 56, child: T(hhmm(j.endedAt ?? j.queuedAt), color: p.faint, size: kSmall,
                align: TextAlign.right)),
        ]),
      ),
    );
  }
}
