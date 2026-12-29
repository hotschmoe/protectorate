import 'dart:async';

import 'package:flutter/material.dart';

import 'icons.dart';
import 'local.dart';
import 'scope.dart';
import 'theme.dart';
import 'widgets.dart';

/// Desktop/mobile fallback card for preview URLs; opens the preview in the system browser.
class PreviewFrame extends StatelessWidget {
  const PreviewFrame({
    super.key,
    required this.url,
    this.csp,
    this.height = 480,
  });

  final String url;
  final String? csp;
  final double height;

  @override
  Widget build(BuildContext context) {
    final p = pal(context);
    final app = AppScope.of(context);
    final uri = Uri.tryParse(url);
    final origin = (uri != null && (uri.scheme == 'http' || uri.scheme == 'https'))
        ? uri.origin
        : null;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: p.dark ? p.side : p.raised,
        borderRadius: BorderRadius.circular(kCardRadius),
        border: Border.all(color: p.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Icon16(Glyph.previews, color: p.dim, size: 14),
              const T('External preview', weight: FontWeight.w500, size: kSmall),
              if (origin != null) Pill(origin, color: p.info),
              if (csp != null && csp!.isNotEmpty) Pill('CSP', color: p.ok),
            ],
          ),
          const SizedBox(height: 6),
          T(url, mono: true, size: kSmall, color: p.dim, maxLines: 2),
          if (csp != null && csp!.isNotEmpty) ...[
            const SizedBox(height: 4),
            T('CSP: $csp', mono: true, size: 11.5, color: p.faint, maxLines: 2),
          ],
          const SizedBox(height: 10),
          Btn(
            'Open in browser',
            dense: true,
            kind: BtnKind.primary,
            glyph: Glyph.external,
            onTap: () => unawaited(app.act(() => openUrl(url))),
          ),
        ],
      ),
    );
  }
}
