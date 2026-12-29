import 'dart:async';
import 'dart:js_interop';

import 'package:flutter/material.dart';

import 'icons.dart';
import 'local.dart';
import 'scope.dart';
import 'theme.dart';
import 'widgets.dart';

extension type _Element._(JSObject _) implements JSObject {
  external void setAttribute(JSString name, JSString value);
  external _Style get style;
}

extension type _Style._(JSObject _) implements JSObject {
  external set border(JSString value);
  external set width(JSString value);
  external set height(JSString value);
}

/// Renders a preview URL inside a sandboxed separate-origin iframe with no hub credentials.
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
    final origin = pageOrigin();
    final isHttp = uri != null && (uri.scheme == 'http' || uri.scheme == 'https');
    final sameOrigin = isHttp && origin != null && uri.origin == origin;

    if (!isHttp || origin == null || sameOrigin) {
      final reason = !isHttp
          ? 'Only http and https preview URLs can be embedded inline.'
          : origin == null
          ? 'Cannot verify a separate origin for inline embedding.'
          : 'Refused to embed same-origin URL ($origin) to isolate preview content from the hub.';
      return Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: p.dark ? p.side : p.raised,
          borderRadius: BorderRadius.circular(kCardRadius),
          border: Border.all(color: p.warn.withValues(alpha: 0.4)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon16(Glyph.alert, color: p.warn, size: 14),
                const SizedBox(width: 8),
                Expanded(child: T('Inline embed blocked', weight: FontWeight.w600, color: p.warn)),
              ],
            ),
            const SizedBox(height: 6),
            T(reason, color: p.dim, size: kSmall, maxLines: 3),
            const SizedBox(height: 6),
            T(url, mono: true, size: kSmall, color: p.faint, maxLines: 2),
            if (isHttp) ...[
              const SizedBox(height: 10),
              Btn(
                'Open in new tab',
                dense: true,
                glyph: Glyph.external,
                onTap: () => unawaited(app.act(() => openUrl(url))),
              ),
            ],
          ],
        ),
      );
    }

    return Container(
      height: height,
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(kCardRadius),
        border: Border.all(color: p.line),
      ),
      clipBehavior: Clip.antiAlias,
      child: HtmlElementView.fromTagName(
        key: ValueKey(url),
        tagName: 'iframe',
        onElementCreated: (Object raw) {
          final el = raw as _Element;
          el.setAttribute('src'.toJS, url.toJS);
          el.setAttribute(
            'sandbox'.toJS,
            'allow-scripts allow-forms allow-downloads allow-same-origin'.toJS,
          );
          el.setAttribute('referrerpolicy'.toJS, 'no-referrer'.toJS);
          el.style.border = 'none'.toJS;
          el.style.width = '100%'.toJS;
          el.style.height = '100%'.toJS;
        },
      ),
    );
  }
}
