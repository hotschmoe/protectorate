import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/painting.dart';

/// Pure-Dart, dependency-free incremental VT/ANSI terminal screen buffer.
class VtTerminalBuffer {
  VtTerminalBuffer({int cols = 120, int rows = 36})
    : _cols = cols.clamp(minCols, maxCols),
      _rows = rows.clamp(minRows, maxRows) {
    _screen = List<_VtLine>.generate(_rows, (_) => _VtLine());
    _resetDecoder();
  }

  static const int minCols = 20;
  static const int maxCols = 400;
  static const int minRows = 5;
  static const int maxRows = 200;
  static const int maxBufferBytes = 256 * 1024;
  static const int _maxOscBytes = 4096;
  static const int _maxCsiBytes = 256;

  int _cols;
  int _rows;
  int _row = 0;
  int _col = 0;
  bool _pendingWrap = false;
  int _droppedBytes = 0;
  int _totalCellBytes = 0;

  _VtStyle _style = _VtStyle.normal;
  _ParseState _state = _ParseState.ground;
  final StringBuffer _csiBuf = StringBuffer();
  int _oscLen = 0;

  final List<_VtLine> _scrollback = [];
  late List<_VtLine> _screen;

  late ByteConversionSink _utf8Sink;
  bool _acceptUtf8 = true;

  int get cols => _cols;
  int get rows => _rows;
  int get droppedBytes => _droppedBytes;

  int get _newlineOverhead {
    final total = _scrollback.length + _screen.length;
    return total > 1 ? total - 1 : 0;
  }

  int get bufferBytes => _totalCellBytes + _newlineOverhead;

  bool get isEmpty {
    if (_scrollback.isNotEmpty) return false;
    for (final line in _screen) {
      if (line.cells.isNotEmpty) return false;
    }
    return true;
  }

  void addDroppedBytes(int count) {
    if (count > 0) _droppedBytes += count;
  }

  void _resetDecoder() {
    _utf8Sink = const Utf8Decoder(allowMalformed: true).startChunkedConversion(
      _ChunkStringSink((chunk) {
        if (!_acceptUtf8 || chunk.isEmpty) return;
        for (final rune in chunk.runes) {
          _consumeRune(rune);
        }
      }),
    );
  }

  /// Feeds raw PTY output bytes through the incremental UTF-8 decoder and VT parser.
  void addBytes(Uint8List bytes) {
    if (bytes.isEmpty) return;
    _utf8Sink.add(bytes);
  }

  /// Resizes the active viewport, clamped to [minCols]..[maxCols] x [minRows]..[maxRows].
  void resize(int cols, int rows) {
    final newCols = cols.clamp(minCols, maxCols);
    final newRows = rows.clamp(minRows, maxRows);
    if (newCols == _cols && newRows == _rows) return;
    _cols = newCols;
    if (newRows > _rows) {
      while (_screen.length < newRows) {
        if (_scrollback.isNotEmpty) {
          _screen.insert(0, _scrollback.removeLast());
          _row++;
        } else {
          _screen.add(_VtLine());
        }
      }
    } else if (newRows < _rows) {
      while (_screen.length > newRows) {
        final lastIdx = _screen.length - 1;
        if (lastIdx > _row && _screen[lastIdx].cells.isEmpty) {
          _screen.removeLast();
        } else {
          _scrollback.add(_screen.removeAt(0));
          if (_row > 0) _row--;
        }
      }
    }
    _rows = newRows;
    _row = _row.clamp(0, _rows - 1);
    _col = _col.clamp(0, _cols - 1);
    _pendingWrap = false;
    _enforceMaxBytes();
  }

  /// Resets screen content, scrollback, parser state, UTF-8 decoder state, and dropped bytes.
  void clear() {
    _acceptUtf8 = false;
    try {
      _utf8Sink.close();
    } catch (_) {
      // Discard incomplete trailing UTF-8 sequence from prior session.
    }
    _acceptUtf8 = true;
    _resetDecoder();

    _scrollback.clear();
    _screen = List<_VtLine>.generate(_rows, (_) => _VtLine());
    _row = 0;
    _col = 0;
    _pendingWrap = false;
    _droppedBytes = 0;
    _totalCellBytes = 0;
    _style = _VtStyle.normal;
    _state = _ParseState.ground;
    _csiBuf.clear();
    _oscLen = 0;
  }

  void _consumeRune(int rune) {
    switch (_state) {
      case _ParseState.ground:
        _handleGround(rune);
      case _ParseState.escape:
        _handleEscape(rune);
      case _ParseState.escIntermediate:
        if (rune >= 0x30 && rune <= 0x7E) {
          _state = _ParseState.ground;
        } else if (rune == 0x1B) {
          _state = _ParseState.escape;
        }
      case _ParseState.csi:
        _handleCsi(rune);
      case _ParseState.osc:
        _handleOsc(rune);
      case _ParseState.oscEsc:
        if (rune == 0x5C) {
          // ST (ESC \)
          _oscLen = 0;
          _state = _ParseState.ground;
        } else if (rune == 0x07) {
          _oscLen = 0;
          _state = _ParseState.ground;
        } else {
          _oscLen += 2;
          if (_oscLen > _maxOscBytes) {
            _oscLen = 0;
            _state = _ParseState.ground;
          } else {
            _state = _ParseState.osc;
          }
        }
    }
  }

  void _handleGround(int rune) {
    switch (rune) {
      case 0x1B: // ESC
        _state = _ParseState.escape;
      case 0x0D: // CR (\r)
        _col = 0;
        _pendingWrap = false;
      case 0x0A: // LF (\n)
        _pendingWrap = false;
        _lineFeed();
      case 0x0B: // VT
      case 0x0C: // FF
        _pendingWrap = false;
        _lineFeed();
      case 0x08: // BS (\b)
        _pendingWrap = false;
        if (_col > 0) _col--;
      case 0x09: // HT (\t)
        _pendingWrap = false;
        _col = math.min(_cols - 1, ((_col ~/ 8) + 1) * 8);
      default:
        if (rune < 0x20 || rune == 0x7F) return;
        _putRune(rune);
    }
  }

  void _handleEscape(int rune) {
    if (rune == 0x5B) {
      // CSI: ESC [
      _csiBuf.clear();
      _state = _ParseState.csi;
    } else if (rune == 0x5D) {
      // OSC: ESC ]
      _oscLen = 0;
      _state = _ParseState.osc;
    } else if (rune == 0x44) {
      // IND (index / linefeed)
      _pendingWrap = false;
      _lineFeed();
      _state = _ParseState.ground;
    } else if (rune == 0x45) {
      // NEL (next line)
      _col = 0;
      _pendingWrap = false;
      _lineFeed();
      _state = _ParseState.ground;
    } else if (rune == 0x63) {
      // RIS (full reset)
      _resetScreen();
      _state = _ParseState.ground;
    } else if (rune >= 0x20 && rune <= 0x2F) {
      // Charset/intermediate escape sequence (e.g. ESC ( B, ESC # 8).
      _state = _ParseState.escIntermediate;
    } else {
      _state = _ParseState.ground;
    }
  }

  void _handleCsi(int rune) {
    if (rune == 0x1B) {
      _csiBuf.clear();
      _state = _ParseState.escape;
      return;
    }
    if (rune < 0x20) {
      // Execute embedded C0 controls cleanly without corrupting CSI state.
      _handleGround(rune);
      return;
    }
    if (rune >= 0x40 && rune <= 0x7E) {
      final raw = _csiBuf.toString();
      _csiBuf.clear();
      _state = _ParseState.ground;
      _executeCsi(raw, rune);
      return;
    }
    if (_csiBuf.length >= _maxCsiBytes) {
      _csiBuf.clear();
      _state = _ParseState.ground;
      return;
    }
    _csiBuf.writeCharCode(rune);
  }

  void _handleOsc(int rune) {
    if (rune == 0x07) {
      _oscLen = 0;
      _state = _ParseState.ground;
      return;
    }
    if (rune == 0x1B) {
      _state = _ParseState.oscEsc;
      return;
    }
    _oscLen += _runeUtf8Len(rune);
    if (_oscLen > _maxOscBytes) {
      _oscLen = 0;
      _state = _ParseState.ground;
    }
  }

  void _executeCsi(String raw, int finalByte) {
    // Swallow private CSI sequences (e.g. ?25l, ?25h, ?1049h, >0c, etc.).
    if (raw.isNotEmpty) {
      final c0 = raw.codeUnitAt(0);
      if (c0 == 0x3F || c0 == 0x3E || c0 == 0x3C || c0 == 0x3D) {
        return;
      }
    }
    final cmd = String.fromCharCode(finalByte);
    final params = _parseCsiParams(raw);
    switch (cmd) {
      case 'A': // CUU - cursor up
        _pendingWrap = false;
        _row = math.max(0, _row - _param(params, 0, 1));
      case 'B': // CUD - cursor down
        _pendingWrap = false;
        _row = math.min(_rows - 1, _row + _param(params, 0, 1));
      case 'C': // CUF - cursor forward
        _pendingWrap = false;
        _col = math.min(_cols - 1, _col + _param(params, 0, 1));
      case 'D': // CUB - cursor back
        _pendingWrap = false;
        _col = math.max(0, _col - _param(params, 0, 1));
      case 'G': // CHA - cursor horizontal absolute (1-based)
        _pendingWrap = false;
        _col = (_param(params, 0, 1) - 1).clamp(0, _cols - 1);
      case 'H': // CUP - cursor position (row;col, 1-based)
      case 'f': // HVP - same as CUP
        _pendingWrap = false;
        _row = (_param(params, 0, 1) - 1).clamp(0, _rows - 1);
        _col = (_param(params, 1, 1) - 1).clamp(0, _cols - 1);
      case 'J': // ED - erase in display
        _eraseDisplay(params.isEmpty ? 0 : (params[0] ?? 0));
      case 'K': // EL - erase in line
        _eraseLine(params.isEmpty ? 0 : (params[0] ?? 0));
      case 'm': // SGR - select graphic rendition
        _applySgr(params);
      default:
        // Swallow unrecognized CSI sequences cleanly.
        break;
    }
  }

  List<int?> _parseCsiParams(String raw) {
    if (raw.isEmpty) return const [];
    final out = <int?>[];
    for (final part in raw.split(';')) {
      if (part.isEmpty) {
        out.add(null);
      } else {
        out.add(int.tryParse(part));
      }
    }
    return out;
  }

  int _param(List<int?> params, int idx, int def) {
    if (idx >= params.length) return def;
    final v = params[idx];
    return (v == null || v <= 0) ? def : v;
  }

  void _eraseDisplay(int mode) {
    switch (mode) {
      case 0: // Cursor to end of display
        _clearLineFrom(_screen[_row], _col);
        for (var r = _row + 1; r < _screen.length; r++) {
          _clearLine(_screen[r]);
        }
      case 1: // Start of display to cursor
        for (var r = 0; r < _row; r++) {
          _clearLine(_screen[r]);
        }
        _clearLineTo(_screen[_row], _col);
      case 2: // Entire display
        for (final line in _screen) {
          _clearLine(line);
        }
      case 3: // Entire display + scrollback
        for (final line in _scrollback) {
          _totalCellBytes -= line.utf8Bytes;
        }
        _scrollback.clear();
        for (final line in _screen) {
          _clearLine(line);
        }
    }
  }

  void _eraseLine(int mode) {
    final line = _screen[_row];
    switch (mode) {
      case 0:
        _clearLineFrom(line, _col);
      case 1:
        _clearLineTo(line, _col);
      case 2:
        _clearLine(line);
    }
  }

  void _clearLine(_VtLine line) {
    if (line.cells.isEmpty) return;
    _totalCellBytes -= line.utf8Bytes;
    line.cells.clear();
    line.utf8Bytes = 0;
  }

  void _clearLineFrom(_VtLine line, int col) {
    if (col <= 0) {
      _clearLine(line);
      return;
    }
    if (col >= line.cells.length) return;
    var removed = 0;
    for (var i = col; i < line.cells.length; i++) {
      removed += line.cells[i].utf8Bytes;
    }
    line.cells.removeRange(col, line.cells.length);
    line.utf8Bytes -= removed;
    _totalCellBytes -= removed;
  }

  void _clearLineTo(_VtLine line, int col) {
    final end = math.min(col, line.cells.length - 1);
    for (var i = 0; i <= end; i++) {
      final old = line.cells[i];
      if (old.ch == ' ' && old.style == _VtStyle.normal) continue;
      final delta = 1 - old.utf8Bytes;
      line.cells[i] = const _VtCell(' ', _VtStyle.normal, 1);
      line.utf8Bytes += delta;
      _totalCellBytes += delta;
    }
  }

  void _applySgr(List<int?> params) {
    final codes = params.isEmpty
        ? const [0]
        : [for (final p in params) p ?? 0];
    var fg = _style.fg;
    var bg = _style.bg;
    var attrs = _style.attrs;
    var i = 0;
    while (i < codes.length) {
      final c = codes[i];
      if (c == 0) {
        fg = _VtStyle.defaultColor;
        bg = _VtStyle.defaultColor;
        attrs = 0;
      } else if (c == 1) {
        attrs |= _VtStyle.attrBold;
      } else if (c == 2) {
        attrs |= _VtStyle.attrDim;
      } else if (c == 3) {
        attrs |= _VtStyle.attrItalic;
      } else if (c == 4) {
        attrs |= _VtStyle.attrUnderline;
      } else if (c == 7) {
        attrs |= _VtStyle.attrInverse;
      } else if (c == 22) {
        attrs &= ~(_VtStyle.attrBold | _VtStyle.attrDim);
      } else if (c == 23) {
        attrs &= ~_VtStyle.attrItalic;
      } else if (c == 24) {
        attrs &= ~_VtStyle.attrUnderline;
      } else if (c == 27) {
        attrs &= ~_VtStyle.attrInverse;
      } else if (c >= 30 && c <= 37) {
        fg = c - 30;
      } else if (c == 39) {
        fg = _VtStyle.defaultColor;
      } else if (c >= 40 && c <= 47) {
        bg = c - 40;
      } else if (c == 49) {
        bg = _VtStyle.defaultColor;
      } else if (c >= 90 && c <= 97) {
        fg = (c - 90) + 8;
      } else if (c >= 100 && c <= 107) {
        bg = (c - 100) + 8;
      } else if (c == 38 || c == 48) {
        if (i + 1 >= codes.length) break;
        final mode = codes[i + 1];
        if (mode == 5) {
          if (i + 2 >= codes.length) break;
          final idx = codes[i + 2].clamp(0, 255);
          final encoded = _VtStyle.color256Flag | idx;
          if (c == 38) {
            fg = encoded;
          } else {
            bg = encoded;
          }
          i += 2;
        } else if (mode == 2) {
          if (i + 4 >= codes.length) break;
          final r = codes[i + 2].clamp(0, 255);
          final g = codes[i + 3].clamp(0, 255);
          final b = codes[i + 4].clamp(0, 255);
          final encoded = _VtStyle.colorRgbFlag | (r << 16) | (g << 8) | b;
          if (c == 38) {
            fg = encoded;
          } else {
            bg = encoded;
          }
          i += 4;
        } else {
          break;
        }
      }
      i++;
    }
    _style = _VtStyle(fg: fg, bg: bg, attrs: attrs);
  }

  void _resetScreen() {
    _scrollback.clear();
    _screen = List<_VtLine>.generate(_rows, (_) => _VtLine());
    _row = 0;
    _col = 0;
    _pendingWrap = false;
    _totalCellBytes = 0;
    _style = _VtStyle.normal;
  }

  void _lineFeed() {
    if (_row < _rows - 1) {
      _row++;
    } else {
      _scrollback.add(_screen.removeAt(0));
      _screen.add(_VtLine());
      _enforceMaxBytes();
    }
  }

  void _putRune(int rune) {
    if (_pendingWrap) {
      _col = 0;
      _lineFeed();
      _pendingWrap = false;
    }
    final line = _screen[_row];
    while (line.cells.length <= _col) {
      line.cells.add(const _VtCell(' ', _VtStyle.normal, 1));
      line.utf8Bytes += 1;
      _totalCellBytes += 1;
    }
    final ch = String.fromCharCode(rune);
    final newBytes = _runeUtf8Len(rune);
    final old = line.cells[_col];
    line.cells[_col] = _VtCell(ch, _style, newBytes);
    final delta = newBytes - old.utf8Bytes;
    line.utf8Bytes += delta;
    _totalCellBytes += delta;

    if (_col >= _cols - 1) {
      _pendingWrap = true;
    } else {
      _col++;
    }
    _enforceMaxBytes();
  }

  void _enforceMaxBytes() {
    while (bufferBytes > maxBufferBytes) {
      if (_scrollback.isNotEmpty) {
        final removed = _scrollback.removeAt(0);
        _totalCellBytes -= removed.utf8Bytes;
        _droppedBytes += removed.utf8Bytes + 1;
      } else if (_screen.length > 1) {
        final removed = _screen.removeAt(0);
        _screen.add(_VtLine());
        if (_row > 0) _row--;
        _totalCellBytes -= removed.utf8Bytes;
        _droppedBytes += removed.utf8Bytes + 1;
      } else {
        break;
      }
    }
  }

  /// Builds a styled [TextSpan] tree across scrollback and active screen lines,
  /// coalescing adjacent cells with identical styles.
  TextSpan buildTextSpan(TextStyle baseStyle, Color defaultFg, Color defaultBg) {
    final dark = defaultBg.computeLuminance() < 0.5;
    var lastScreenLine = -1;
    for (var i = _screen.length - 1; i >= 0; i--) {
      if (_screen[i].cells.isNotEmpty) {
        lastScreenLine = i;
        break;
      }
    }
    final totalLines = _scrollback.length + (lastScreenLine + 1);
    if (totalLines == 0) {
      return TextSpan(text: '', style: baseStyle.copyWith(color: defaultFg));
    }

    final spans = <TextSpan>[];
    final runBuf = StringBuffer();
    _VtStyle? runStyle;

    void flushRun() {
      if (runBuf.isEmpty || runStyle == null) return;
      spans.add(
        TextSpan(
          text: runBuf.toString(),
          style: _resolveStyle(runStyle!, baseStyle, defaultFg, defaultBg, dark),
        ),
      );
      runBuf.clear();
    }

    void appendLine(_VtLine line, bool addNewline) {
      for (final cell in line.cells) {
        if (runStyle == null) {
          runStyle = cell.style;
        } else if (runStyle != cell.style) {
          flushRun();
          runStyle = cell.style;
        }
        runBuf.write(cell.ch);
      }
      if (addNewline) {
        if (runStyle == null) {
          runStyle = _VtStyle.normal;
        } else if (runStyle != _VtStyle.normal) {
          flushRun();
          runStyle = _VtStyle.normal;
        }
        runBuf.write('\n');
      }
    }

    for (var i = 0; i < _scrollback.length; i++) {
      appendLine(_scrollback[i], i + 1 < totalLines);
    }
    for (var i = 0; i <= lastScreenLine; i++) {
      appendLine(_screen[i], _scrollback.length + i + 1 < totalLines);
    }
    flushRun();
    return TextSpan(style: baseStyle.copyWith(color: defaultFg), children: spans);
  }

  TextStyle _resolveStyle(
    _VtStyle s,
    TextStyle base,
    Color defaultFg,
    Color defaultBg,
    bool dark,
  ) {
    final inverse = (s.attrs & _VtStyle.attrInverse) != 0;
    final bold = (s.attrs & _VtStyle.attrBold) != 0;
    final dim = (s.attrs & _VtStyle.attrDim) != 0;
    final italic = (s.attrs & _VtStyle.attrItalic) != 0;
    final underline = (s.attrs & _VtStyle.attrUnderline) != 0;

    Color fg = s.fg == _VtStyle.defaultColor ? defaultFg : _decodeColor(s.fg, dark, isBg: false);
    Color? bg = s.bg == _VtStyle.defaultColor ? null : _decodeColor(s.bg, dark, isBg: true);

    if (inverse) {
      final origFg = fg;
      final origBg = bg ?? defaultBg;
      fg = origBg;
      bg = origFg;
    }
    if (dim) {
      fg = fg.withValues(alpha: fg.a * 0.65);
    }

    return base.copyWith(
      color: fg,
      backgroundColor: bg,
      fontWeight: bold ? FontWeight.w600 : FontWeight.w400,
      fontStyle: italic ? FontStyle.italic : FontStyle.normal,
      decoration: underline ? TextDecoration.underline : TextDecoration.none,
    );
  }

  static Color _decodeColor(int encoded, bool dark, {required bool isBg}) {
    if ((encoded & _VtStyle.colorRgbFlag) != 0) {
      return Color(0xFF000000 | (encoded & 0x00FFFFFF));
    }
    if ((encoded & _VtStyle.color256Flag) != 0) {
      return _xterm256(encoded & 0xFF, dark);
    }
    final c = _ansi16(encoded & 0x0F, dark);
    return isBg ? c.withValues(alpha: 0.35) : c;
  }

  static Color _ansi16(int idx, bool dark) {
    if (dark) {
      return switch (idx) {
        0 => const Color(0xFF4F535C),
        1 => const Color(0xFFEF6B73),
        2 => const Color(0xFF7FD962),
        3 => const Color(0xFFFFB454),
        4 => const Color(0xFF59C2FF),
        5 => const Color(0xFFD2A6FF),
        6 => const Color(0xFF73D0FF),
        7 => const Color(0xFFE6E8EC),
        8 => const Color(0xFF767B86),
        9 => const Color(0xFFFF8F96),
        10 => const Color(0xFFA0EA85),
        11 => const Color(0xFFFFCF7A),
        12 => const Color(0xFF8CD5FF),
        13 => const Color(0xFFE0C0FF),
        14 => const Color(0xFF9DE3FF),
        _ => const Color(0xFFFFFFFF),
      };
    }
    return switch (idx) {
      0 => const Color(0xFF2E2A24),
      1 => const Color(0xFFB42318),
      2 => const Color(0xFF157F3C),
      3 => const Color(0xFF9A5B00),
      4 => const Color(0xFF175CD3),
      5 => const Color(0xFF7B3FA0),
      6 => const Color(0xFF0E7490),
      7 => const Color(0xFF4A463F),
      8 => const Color(0xFF6E695F),
      9 => const Color(0xFFD92D20),
      10 => const Color(0xFF1A9E4A),
      11 => const Color(0xFFB56E00),
      12 => const Color(0xFF2E90FA),
      13 => const Color(0xFF9B51E0),
      14 => const Color(0xFF0891B2),
      _ => const Color(0xFF171512),
    };
  }

  static Color _xterm256(int idx, bool dark) {
    if (idx < 16) return _ansi16(idx, dark);
    if (idx < 232) {
      final n = idx - 16;
      const levels = [0, 95, 135, 175, 215, 255];
      final r = levels[n ~/ 36];
      final g = levels[(n ~/ 6) % 6];
      final b = levels[n % 6];
      return Color.fromARGB(255, r, g, b);
    }
    final gray = 8 + (idx - 232) * 10;
    return Color.fromARGB(255, gray, gray, gray);
  }

  static int _runeUtf8Len(int rune) {
    if (rune <= 0x7F) return 1;
    if (rune <= 0x7FF) return 2;
    if (rune <= 0xFFFF) return 3;
    return 4;
  }
}

enum _ParseState { ground, escape, escIntermediate, csi, osc, oscEsc }

class _VtStyle {
  const _VtStyle({required this.fg, required this.bg, required this.attrs});

  static const int defaultColor = -1;
  static const int color256Flag = 0x01000000;
  static const int colorRgbFlag = 0x02000000;

  static const int attrBold = 1 << 0;
  static const int attrDim = 1 << 1;
  static const int attrItalic = 1 << 2;
  static const int attrUnderline = 1 << 3;
  static const int attrInverse = 1 << 4;

  static const _VtStyle normal = _VtStyle(
    fg: defaultColor,
    bg: defaultColor,
    attrs: 0,
  );

  final int fg;
  final int bg;
  final int attrs;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _VtStyle && fg == other.fg && bg == other.bg && attrs == other.attrs;

  @override
  int get hashCode => Object.hash(fg, bg, attrs);
}

class _VtCell {
  const _VtCell(this.ch, this.style, this.utf8Bytes);

  final String ch;
  final _VtStyle style;
  final int utf8Bytes;
}

class _VtLine {
  final List<_VtCell> cells = [];
  int utf8Bytes = 0;
}

class _ChunkStringSink implements Sink<String> {
  _ChunkStringSink(this._onChunk);

  final void Function(String) _onChunk;

  @override
  void add(String data) => _onChunk(data);

  @override
  void close() {}
}
