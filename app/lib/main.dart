import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'api/api.g.dart';
import 'fake_hub.dart';
import 'hub.dart';
import 'local.dart';
import 'real_hub.dart';
import 'scope.dart';
import 'shell.dart';
import 'theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initSettings();
  LicenseRegistry.addLicense(() async* {
    for (final (name, file) in const [('Inter', 'Inter'), ('JetBrains Mono', 'JetBrainsMono')]) {
      final ofl = await rootBundle.loadString('assets/fonts/$file-OFL.txt');
      yield LicenseEntryWithLineBreaks([name], ofl);
    }
  });
  runApp(const App());
}

/// Deep links (`?screen=nodes&theme=light`, `?sleeve=la/app`, `?node=build-arm64`) open a screen
/// directly; on desktop and Android the query is empty. On web the app talks to the hub that
/// served it unless `?hub=<url>` names another or `?hub=fake` asks for the scripted FakeHub
/// (`&update=1` makes it a newer release, for the update banner);
/// `?pair=<code>` pairs this browser with a code from `protectorate device add`.
class App extends StatefulWidget {
  const App({super.key});

  @override
  State<App> createState() => _AppState();
}

class _AppState extends State<App> {
  final Map<String, String> _q = Uri.base.queryParameters;
  late bool _dark = (_q['theme'] ?? loadSetting('theme')) != 'light';
  late String _url = _q['hub'] == 'fake'
      ? ''
      : (_q['hub'] ?? loadSetting('hub_url') ?? pageOrigin() ?? '');
  late String _token = _q['hub'] == 'fake' ? '' : (loadSetting('device_token') ?? '');
  late HubClient _hub = _open(_url, _token);
  int _noticeSeq = 0;
  ({int id, String text, Level level})? _notice;

  HubClient _open(String url, String token) => url.isEmpty
      ? FakeHub(update: _q['update'] == '1')
      : RealHub(url, token: token.isEmpty ? null : token);

  @override
  void initState() {
    super.initState();
    final code = _q['pair'];
    if (code != null && _q['hub'] != 'fake') {
      dropQueryParam('pair');
      unawaited(_pairInitial(code));
    }
  }

  Future<void> _pairInitial(String code) async {
    try {
      final name = await _pair(code);
      if (!mounted) return;
      setState(() {
        _notice = (id: ++_noticeSeq, text: 'Paired as $name', level: Level.info);
      });
    } catch (e) {
      if (!mounted) return;
      final msg = e is StateError ? e.message : '$e';
      setState(() {
        _notice = (id: ++_noticeSeq, text: 'Pairing failed: $msg', level: Level.alarm);
      });
    }
  }

  /// An empty URL means the scripted FakeHub. A real hub's URL and token are kept on the device.
  void _connect(String url, String token) {
    final u = url.trim();
    final t = token.trim();
    if (u.isNotEmpty) {
      saveSetting('hub_url', u == pageOrigin() ? null : u);
      saveSetting('device_token', t);
    } else {
      saveSetting('hub_url', null);
      saveSetting('device_token', null);
      saveSetting('device_id', null);
    }
    if (u == _url && t == _token) return;
    _hub.close();
    setState(() {
      _url = u;
      _token = t;
      _hub = _open(u, t);
    });
  }

  /// Trades a pairing code for this device's token and connects with it.
  Future<String> _pair(String code, {String? url}) async {
    final target = (url ?? _url).trim();
    if (target.isEmpty) throw StateError('set the hub URL first');
    final r = await HubApi(Uri.parse(target)).pairDevice(PairDeviceRequest(code: code.trim()));
    saveSetting('device_id', r.device.id);
    _connect(target, r.token);
    return r.device.name;
  }

  @override
  void dispose() {
    _hub.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = _dark ? Palette.amber : Palette.paper;
    final screen = Screen.values.where((s) => s.name == _q['screen']).firstOrNull ?? Screen.envoy;
    return MaterialApp(
      title: 'Protectorate',
      debugShowCheckedModeBanner: false,
      theme: buildTheme(p),
      home: Shell(
        key: ObjectKey(_hub),
        hub: _hub,
        dark: _dark,
        setDark: (v) {
          saveSetting('theme', v ? 'dark' : 'light');
          setState(() => _dark = v);
        },
        hubUrl: _url,
        hubToken: _token,
        connect: _connect,
        pair: _pair,
        initial: screen,
        pendingSleeve: _q['sleeve'],
        pendingNode: _q['node'],
        notice: _notice,
        onNoticeShown: () => _notice = null,
      ),
    );
  }
}
