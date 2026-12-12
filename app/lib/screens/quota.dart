import 'package:flutter/material.dart';

import '../api/api.g.dart';
import '../derived.dart';
import '../icons.dart';
import '../scope.dart';
import '../theme.dart';
import '../widgets.dart';

(String, Color) readingWord(Palette p, QuotaReading r, {bool local = false}) => switch (r) {
  QuotaReading.ok => (local ? 'Online' : 'Fresh', p.ok),
  QuotaReading.stale => ('Stale', p.warn),
  QuotaReading.error => (local ? 'Offline' : 'Error', p.alarm),
  QuotaReading.unknown => ('Unknown', p.faint),
};

String _localSpeedLabel(Quota q) {
  final note = q.note;
  final tokMatch = RegExp(r'(\d+(?:\.\d+)?)\s*tok/s').firstMatch(note);
  if (tokMatch != null) return '${tokMatch.group(1)} tok/s';
  final msMatch = RegExp(r'(\d+)\s*ms').firstMatch(note);
  if (msMatch != null) return '${msMatch.group(1)} ms';
  return '';
}

class QuotaScreen extends StatelessWidget {
  const QuotaScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = pal(context);
    final phone = Look.of(context).phone;
    final qs = app.state.quotas;
    if (qs.isEmpty) return const EmptyState('No subscriptions', glyph: Glyph.quota);
    return Tick(builder: (c, now) => ListView(
      padding: const EdgeInsets.symmetric(vertical: 20),
      children: [
        Wrap(
          spacing: 12,
          runSpacing: 12,
          children: [
            for (final q in qs)
              SizedBox(
                width: phone ? double.infinity : 420,
                child: Panel(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(children: [
                        T(cap(q.subscription.wire), weight: FontWeight.w600, size: kBody),
                        const SizedBox(width: 10),
                        Expanded(child: T(q.plan, color: p.dim)),
                        Pill(
                          readingWord(p, q.reading, local: q.subscription == Subscription.local).$1,
                          color: readingWord(p, q.reading, local: q.subscription == Subscription.local).$2,
                          dot: true,
                        ),
                      ]),
                      const SizedBox(height: 2),
                      T('Fetched ${span(now.difference(q.fetchedAt))} ago', color: p.faint, size: kSmall),
                      const SizedBox(height: 14),
                      if (q.windows.isEmpty && q.credits == null && q.note.isEmpty)
                        const EmptyState('No windows reported', compact: true),
                      for (final w in q.windows)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              T(w.label, color: p.dim, weight: FontWeight.w500, maxLines: null),
                              const SizedBox(height: 3),
                              Meter(w.usedPct == null ? null : w.usedPct! / 100, width: null),
                              if (w.resetsAt != null)
                                Padding(
                                  padding: const EdgeInsets.only(top: 3),
                                  child: T(
                                    _resetLine(w.resetsAt!, now),
                                    color: p.faint,
                                    size: kSmall,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      if (q.credits case final credits?)
                        if (_hasCreditsInfo(credits))
                          Padding(
                            padding: const EdgeInsets.only(bottom: 10),
                            child: Wrap(
                              spacing: 8,
                              runSpacing: 6,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                if (credits.limitReached == true)
                                  Pill('Limit reached', color: p.alarm, dot: true),
                                if (credits.overageLimitReached == true)
                                  Pill('Overage limit', color: p.alarm),
                                if (credits.hasCredits != null)
                                  Pill(
                                    credits.hasCredits! ? 'Has credits' : 'No credits',
                                    color: credits.hasCredits! ? p.ok : p.dim,
                                  ),
                                if (credits.balance != null)
                                  T(
                                    'Balance ${credits.balance!.toStringAsFixed(2)}',
                                    color: p.dim,
                                    size: kSmall,
                                    mono: true,
                                  ),
                                if (credits.perHour != null)
                                  T(
                                    '${credits.perHour!.toStringAsFixed(2)}/hr',
                                    color: p.faint,
                                    size: kSmall,
                                    mono: true,
                                  ),
                              ],
                            ),
                          ),
                      if (q.note.isNotEmpty)
                        T(q.note, color: q.reading == QuotaReading.ok ? p.dim : p.warn, maxLines: null,
                            size: kSmall),
                    ],
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 20),
        T('Readers are read-only.', color: p.faint, maxLines: null, size: kSmall),
      ],
    ));
  }

  static bool _hasCreditsInfo(QuotaCredits c) =>
      c.balance != null ||
      c.limitReached != null ||
      c.hasCredits != null ||
      c.perHour != null ||
      c.overageLimitReached == true;

  static String _resetLine(DateTime resetsAt, DateTime now) {
    final d = resetsAt.difference(now);
    if (d.isNegative) return 'resetting';
    return 'Resets in ${span(d)}  (${_day(resetsAt, now)} ${hhmm(resetsAt)})';
  }

  static String _day(DateTime t, DateTime now) {
    const days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    final d = DateTime(t.year, t.month, t.day).difference(DateTime(now.year, now.month, now.day)).inDays;
    return d == 0 ? 'today' : days[t.weekday - 1];
  }
}

/// Quota beside Envoy's chat: the tightest window of each subscription.
class QuotaMini extends StatelessWidget {
  const QuotaMini({super.key});

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = pal(context);
    if (app.state.quotas.isEmpty) return const EmptyState('No subscriptions', compact: true);
    return Tick(builder: (c, now) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final q in app.state.quotas)
          SizedBox(
            height: 26,
            child: q.subscription == Subscription.local && q.windows.isEmpty
                ? Row(children: [
                    Flexible(flex: 90, child: SizedBox(width: 90, child: T(cap(q.subscription.wire), color: p.dim))),
                    Expanded(
                      flex: 170,
                      child: T(
                        readingWord(p, q.reading, local: true).$1,
                        color: readingWord(p, q.reading, local: true).$2,
                        size: kSmall,
                      ),
                    ),
                    Flexible(
                      flex: 64,
                      child: SizedBox(
                        width: 64,
                        child: T(_localSpeedLabel(q), color: p.faint, size: kSmall, align: TextAlign.right),
                      ),
                    ),
                  ])
                : Row(children: [
                    Flexible(flex: 90, child: SizedBox(width: 90, child: T(cap(q.subscription.wire), color: p.dim))),
                    Flexible(flex: 80, child: SizedBox(width: 80, child: T(q.tightest?.label ?? (q.subscription == Subscription.antigravity ? 'agy CLI' : '-'), color: p.faint, size: kSmall))),
                    Expanded(flex: 90, child: LayoutBuilder(builder: (context, constraints) =>
                        Meter(q.tightest?.usedPct == null ? null : q.tightest!.usedPct! / 100,
                            width: null, pct: constraints.maxWidth >= 40))),
                    Flexible(flex: 64, child: SizedBox(
                      width: 64,
                      child: T(
                        q.tightest?.resetsAt == null
                            ? ''
                            : (q.tightest!.resetsAt!.difference(now).isNegative
                                  ? 'resetting'
                                  : span(q.tightest!.resetsAt!.difference(now))),
                        color: q.reading == QuotaReading.stale ? p.warn : p.faint,
                        size: kSmall,
                        align: TextAlign.right,
                      ),
                    )),
                  ]),
          ),
      ],
    ));
  }
}
