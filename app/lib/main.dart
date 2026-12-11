import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform, HttpClient, ContentType;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_background/flutter_background.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'config.dart';
import 'overlay.dart';
import 'peer_link.dart';

void main() => runApp(const ScreenLinkApp());

class ScreenLinkApp extends StatelessWidget {
  const ScreenLinkApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: kAppName,
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorSchemeSeed: const Color(0xFF2563EB), useMaterial3: true),
      darkTheme: ThemeData(colorSchemeSeed: const Color(0xFF2563EB), useMaterial3: true, brightness: Brightness.dark),
      home: const HomePage(),
    );
  }
}

enum Stage { enter, connecting, waiting, connected, sharing, ended }

/// Same alphabet as admin.html: no 0/O, 1/I/L.
final _codeChars = RegExp(r'^[A-HJKMNP-Z2-9]{10}$');

String cleanCode(String v) {
  // Accept a pasted link too: ...#c=K7PQ2-M9XRT
  final m = RegExp(r'[#&?]c=([A-Za-z0-9-]+)').firstMatch(v);
  final raw = m != null ? m.group(1)! : v;
  final s = raw.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');
  return s.length > 10 ? s.substring(0, 10) : s;
}

String prettyCode(String c) => c.length > 5 ? '${c.substring(0, 5)}-${c.substring(5)}' : c;

class _CodeFormatter extends TextInputFormatter {
  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    final p = prettyCode(cleanCode(newValue.text));
    return TextEditingValue(text: p, selection: TextSelection.collapsed(offset: p.length));
  }
}

class _Msg {
  _Msg(this.me, this.text) : ts = DateTime.now();
  final bool me;
  final String text;
  final DateTime ts;
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  final _code = TextEditingController();
  final _name = TextEditingController();
  final _chatCtrl = TextEditingController();
  final List<_Msg> _chat = [];

  Stage _stage = Stage.enter;
  String _error = '';
  String _agent = 'Support';
  String _secCode = '';
  String _endTitle = '';
  String _endText = '';
  String _note = '';
  bool _requested = false;
  bool _canDraw = false; // "Display over other apps" allowed
  bool _ptrWanted = false; // the agent tried to point but permission is missing

  Signaling? _sig;
  PeerLink? _link;
  MediaStream? _stream;
  Timer? _connectTimeout;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _checkOverlay();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cleanup();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // back from the "Display over other apps" settings screen
    if (state == AppLifecycleState.resumed) _checkOverlay();
  }

  Future<void> _checkOverlay() async {
    if (!Platform.isAndroid) return;
    final ok = await PointerOverlay.canDraw();
    if (mounted && ok != _canDraw) setState(() => _canDraw = ok);
  }

  // --------------------------------------------------------- agent's pointer
  Future<void> _onPointer(Map<String, dynamic> d, {required bool isMark}) async {
    if (_stage != Stage.sharing || !Platform.isAndroid) return;
    if (d['hide'] != null) {
      await PointerOverlay.hidePointer();
      return;
    }
    final ok = isMark ? await PointerOverlay.mark(d['x'], d['y']) : await PointerOverlay.pointer(d['x'], d['y']);
    if (!ok && !_ptrWanted && mounted) {
      setState(() => _ptrWanted = true);
      HapticFeedback.mediumImpact();
    }
    if (isMark) HapticFeedback.heavyImpact();
  }

  // ---------------------------------------------------------------- connect
  Future<void> _connect() async {
    final code = cleanCode(_code.text);
    if (!_codeChars.hasMatch(code)) {
      setState(() => _error = 'Please enter the full code from your support agent (10 characters).');
      return;
    }
    setState(() {
      _error = '';
      _stage = Stage.connecting;
    });

    // Only codes created in the real admin panel are accepted.
    try {
      if (!await _codeOk(code)) {
        _fail('This code is not active. Check the code or ask your support agent for a new one.');
        return;
      }
    } catch (_) {
      _fail('Could not check the code. Check your internet connection and try again.');
      return;
    }
    if (!mounted || _stage != Stage.connecting) return;

    final adminId = '$kPrefix-$code';
    final sig = Signaling('$kPrefix-app-${randomToken(20)}');
    _sig = sig;
    try {
      await sig.connect();
    } catch (_) {
      _fail('Could not reach the server. Check your internet connection and try again.');
      return;
    }

    final link = PeerLink(sig, adminId);
    _link = link;
    sig.onMessage = (m) => link.handle(m);
    sig.onClosed = (_) {
      if (_stage == Stage.connecting) _fail('Connection lost. Please try again.');
    };

    link.onOpen = () async {
      _connectTimeout?.cancel();
      link.send({'t': 'hello', 'name': _name.text.trim(), 'mobile': false, 'app': 'android'});
      setState(() => _stage = Stage.waiting); // the agent must press "Allow"
      final sc = await link.securityCode();
      if (mounted) setState(() => _secCode = sc);
    };
    link.onData = _onData;
    link.onClose = () {
      if (_stage != Stage.ended && _stage != Stage.enter) {
        _finish('Session ended', 'The support agent closed the session. Thank you!');
      }
    };
    link.onError = (reason) {
      if (_stage == Stage.connecting) {
        _fail(reason == 'peer-unavailable'
            ? 'This code is not active. Check the code or ask your support agent for a new one.'
            : 'Could not connect. Please try again.');
      }
    };
    link.onMediaState = (s) {
      if (!mounted) return;
      setState(() {
        if (s == RTCIceConnectionState.RTCIceConnectionStateConnected ||
            s == RTCIceConnectionState.RTCIceConnectionStateCompleted) {
          _note = '';
        } else if (s == RTCIceConnectionState.RTCIceConnectionStateFailed) {
          _note = 'Your network is blocking the video. Try Wi‑Fi or mobile data instead.';
        }
      });
    };

    _connectTimeout = Timer(const Duration(seconds: 20), () {
      if (_stage == Stage.connecting) {
        _fail('Connection is taking too long. Please check the code and try again.');
      }
    });

    try {
      await link.openData({'name': _name.text.trim()});
    } catch (_) {
      _fail('Could not connect. Please try again.');
    }
  }

  Future<bool> _codeOk(String code) async {
    if (kCodeCheckUrl.isEmpty) return true;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final req = await client.postUrl(Uri.parse(kCodeCheckUrl)).timeout(const Duration(seconds: 10));
      req.headers.set('apikey', kCodeCheckKey);
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode({'c': code}));
      final res = await req.close().timeout(const Duration(seconds: 10));
      final body = await res.transform(utf8.decoder).join();
      if (res.statusCode == 404) return true; // security not installed on the server yet
      if (res.statusCode != 200) throw Exception('check ${res.statusCode}');
      return body.trim() == 'true';
    } finally {
      client.close(force: true);
    }
  }

  void _onData(Map<String, dynamic> d) {
    if (!mounted) return;
    switch (d['t']) {
      case 'chat':
        final text = d['text'];
        if (text is String && text.trim().isNotEmpty) {
          setState(() => _chat.add(_Msg(false, text.length > 1000 ? text.substring(0, 1000) : text)));
          HapticFeedback.mediumImpact();
        }
        break;
      case 'welcome':
        setState(() {
          _agent = (d['agent'] as String?)?.trim().isNotEmpty == true ? d['agent'] as String : 'Support';
          if (_stage == Stage.waiting) _stage = Stage.connected;
        });
        break;
      case 'request':
        if (_stage == Stage.connected) setState(() => _requested = true);
        HapticFeedback.mediumImpact();
        break;
      case 'rejected':
        _finish('Not connected', d['why'] == 'timeout'
            ? 'The support agent did not accept the connection in time. Please contact support again.'
            : 'The support agent did not accept this connection.');
        break;
      case 'busy':
        _fail('Someone else is already using this code. Ask your support agent for a new one.');
        break;
      case 'ptr':
        _onPointer(d, isMark: false);
        break;
      case 'mark':
        _onPointer(d, isMark: true);
        break;
      case 'end':
        _finish('Session ended', 'The support agent ended the session. Thank you!');
        break;
    }
  }

  void _sendChat() {
    final text = _chatCtrl.text.trim();
    if (text.isEmpty || _link == null) return;
    _link!.send({'t': 'chat', 'text': text});
    setState(() {
      _chat.add(_Msg(true, text));
      _chatCtrl.clear();
    });
  }

  Widget _chatBox(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    String hhmm(DateTime t) => '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    return Card(
      margin: const EdgeInsets.only(top: 16),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text('Chat with $_agent', style: const TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 8),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 240),
            child: _chat.isEmpty
                ? Text('Messages from the support agent appear here.', style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13))
                : ListView.builder(
                    shrinkWrap: true,
                    reverse: true,
                    itemCount: _chat.length,
                    itemBuilder: (context, i) {
                      final msg = _chat[_chat.length - 1 - i];
                      return Align(
                        alignment: msg.me ? Alignment.centerRight : Alignment.centerLeft,
                        child: Container(
                          margin: const EdgeInsets.symmetric(vertical: 3),
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                          constraints: const BoxConstraints(maxWidth: 280),
                          decoration: BoxDecoration(
                            color: msg.me ? cs.primary : cs.surfaceContainerHighest,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            SelectableText(msg.text, style: TextStyle(color: msg.me ? cs.onPrimary : cs.onSurface)),
                            Text(hhmm(msg.ts), style: TextStyle(fontSize: 10, color: (msg.me ? cs.onPrimary : cs.onSurface).withValues(alpha: 0.7))),
                          ]),
                        ),
                      );
                    },
                  ),
          ),
          const SizedBox(height: 8),
          Row(children: [
            Expanded(
              child: TextField(
                controller: _chatCtrl,
                maxLength: 1000,
                textInputAction: TextInputAction.send,
                onSubmitted: (_) => _sendChat(),
                decoration: const InputDecoration(hintText: 'Type a message…', counterText: '', isDense: true, border: OutlineInputBorder()),
              ),
            ),
            IconButton.filled(onPressed: _sendChat, icon: const Icon(Icons.send)),
          ]),
        ]),
      ),
    );
  }

  // ------------------------------------------------------------------ share
  Future<void> _share() async {
    setState(() => _note = '');
    try {
      if (Platform.isAndroid) {
        // Android 14+: ask for screen capture first, then start the foreground
        // service (notification), then capture — in this order.
        await Helper.requestCapturePermission();
        final ok = await FlutterBackground.initialize(
          androidConfig: FlutterBackgroundAndroidConfig(
            notificationTitle: kAppName,
            notificationText: 'Your screen is being shared with support',
          ),
        );
        if (ok && !FlutterBackground.isBackgroundExecutionEnabled) {
          await FlutterBackground.enableBackgroundExecution();
        }
      }
      final stream = await navigator.mediaDevices.getDisplayMedia(<String, dynamic>{
        'video': {'frameRate': 15},
        'audio': false,
      });
      _stream = stream;
      final tracks = stream.getVideoTracks();
      if (tracks.isNotEmpty) {
        tracks.first.onEnded = () => _stopSharing(); // stopped from the system notification
      }
      await _link?.startMedia(stream, {'name': _name.text.trim()});
      _link?.send({'t': 'surface', 'v': 'monitor'});
      setState(() {
        _requested = false;
        _stage = Stage.sharing;
        _note = 'Connecting video…';
      });
    } catch (_) {
      await _stopBackground();
      setState(() => _note = 'Screen sharing was not started. Tap the button again and choose "Start now".');
    }
  }

  Future<void> _stopSharing() async {
    if (_stream == null) return;
    await _releaseStream();
    _link?.send({'t': 'stopped'});
    if (mounted && _stage == Stage.sharing) setState(() => _stage = Stage.connected);
  }

  Future<void> _releaseStream() async {
    final s = _stream;
    _stream = null;
    PointerOverlay.remove();
    await _link?.stopMedia();
    if (s != null) {
      for (final t in s.getTracks()) {
        try {
          await t.stop();
        } catch (_) {}
      }
      try {
        await s.dispose();
      } catch (_) {}
    }
    await _stopBackground();
  }

  Future<void> _stopBackground() async {
    try {
      if (Platform.isAndroid && FlutterBackground.isBackgroundExecutionEnabled) {
        await FlutterBackground.disableBackgroundExecution();
      }
    } catch (_) {}
  }

  // ------------------------------------------------------------- end states
  void _fail(String message) {
    _cleanup();
    if (!mounted) return;
    setState(() {
      _stage = Stage.enter;
      _error = message;
    });
  }

  void _finish(String title, String text) {
    _cleanup();
    if (!mounted) return;
    setState(() {
      _stage = Stage.ended;
      _endTitle = title;
      _endText = text;
    });
  }

  void _leave() {
    _link?.send({'t': 'stopped'});
    _finish('Disconnected', 'You left the session.');
  }

  void _cleanup() {
    _connectTimeout?.cancel();
    _releaseStream();
    _link?.close();
    _sig?.close();
    _link = null;
    _sig = null;
    _secCode = '';
    _requested = false;
    _ptrWanted = false;
    _chat.clear();
  }

  // --------------------------------------------------------------------- UI
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Row(mainAxisSize: MainAxisSize.min, children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(7),
            child: Image.asset('icon.png', width: 28, height: 28),
          ),
          const SizedBox(width: 10),
          const Text(kAppName),
        ]),
      ),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              child: _body(context),
            ),
          ),
        ),
      ),
    );
  }

  Widget _body(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final muted = TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant);
    switch (_stage) {
      case Stage.enter:
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text('Connect to support', style: t.headlineSmall),
          const SizedBox(height: 8),
          Text('Enter the code you received from your support agent.', style: muted),
          const SizedBox(height: 20),
          TextField(
            controller: _code,
            textCapitalization: TextCapitalization.characters,
            autocorrect: false,
            enableSuggestions: false,
            inputFormatters: [_CodeFormatter()],
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 24, letterSpacing: 2, fontFamily: 'monospace'),
            decoration: const InputDecoration(labelText: 'Your code', hintText: 'XXXXX-XXXXX', border: OutlineInputBorder()),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _name,
            decoration: const InputDecoration(labelText: 'Your name (optional)', border: OutlineInputBorder()),
          ),
          const SizedBox(height: 12),
          _SafetyNote(),
          const SizedBox(height: 16),
          FilledButton(onPressed: _connect, child: const Padding(padding: EdgeInsets.all(12), child: Text('Connect'))),
          if (_error.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(_error, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ],
        ]);

      case Stage.connecting:
        return const Column(children: [
          CircularProgressIndicator(),
          SizedBox(height: 16),
          Text('Connecting…'),
        ]);

      case Stage.waiting:
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text('Waiting for the agent', style: t.headlineSmall, textAlign: TextAlign.center),
          const SizedBox(height: 8),
          Text('The support agent will let you in in a moment.', style: muted, textAlign: TextAlign.center),
          const SizedBox(height: 20),
          if (_secCode.isNotEmpty) _SecurityCodeBox(code: _secCode),
          const SizedBox(height: 20),
          OutlinedButton(onPressed: _leave, child: const Text('Cancel')),
        ]);

      case Stage.connected:
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Chip(avatar: const Icon(Icons.check_circle, color: Colors.green), label: Text('Connected to $_agent')),
          const SizedBox(height: 12),
          Text('You are connected', style: t.headlineSmall),
          const SizedBox(height: 8),
          Text('When the agent asks, tap the button and choose "Start now". '
              'They will only see your screen — they cannot tap or type on your phone.', style: muted),
          const SizedBox(height: 16),
          if (_requested)
            Card(
              color: Theme.of(context).colorScheme.primaryContainer,
              child: const Padding(
                padding: EdgeInsets.all(12),
                child: Text('The support agent is asking you to share your screen.', style: TextStyle(fontWeight: FontWeight.w600)),
              ),
            ),
          const SizedBox(height: 8),
          FilledButton.icon(
            onPressed: _share,
            icon: const Icon(Icons.screen_share),
            label: const Padding(padding: EdgeInsets.all(12), child: Text('Share my screen')),
          ),
          const SizedBox(height: 8),
          OutlinedButton(onPressed: _leave, child: const Text('Disconnect')),
          if (_note.isNotEmpty) ...[const SizedBox(height: 12), Text(_note, style: muted)],
          if (_secCode.isNotEmpty) ...[
            const SizedBox(height: 16),
            Text('Security code: $_secCode', style: muted.copyWith(fontFamily: 'monospace'), textAlign: TextAlign.center),
          ],
          _chatBox(context),
        ]);

      case Stage.sharing:
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            const Icon(Icons.fiber_manual_record, color: Colors.red),
            const SizedBox(width: 8),
            Text('You are sharing your screen', style: t.titleLarge),
          ]),
          const SizedBox(height: 12),
          Text('$_agent can see your screen. They cannot control your phone.', style: muted, textAlign: TextAlign.center),
          const SizedBox(height: 16),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Text('You can now leave this app and open anything — the agent will see it. '
                  'To stop, come back here or use the notification.', style: muted),
            ),
          ),
          const SizedBox(height: 16),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: _stopSharing,
            child: const Padding(padding: EdgeInsets.all(12), child: Text('Stop sharing')),
          ),
          if (_note.isNotEmpty) ...[const SizedBox(height: 12), Text(_note, style: muted, textAlign: TextAlign.center)],
          if (Platform.isAndroid) _pointerCard(context),
          _chatBox(context),
        ]);

      case Stage.ended:
        return Column(children: [
          Text(_endTitle, style: t.headlineSmall),
          const SizedBox(height: 8),
          Text(_endText, style: muted, textAlign: TextAlign.center),
          const SizedBox(height: 20),
          FilledButton(
            onPressed: () => setState(() {
              _stage = Stage.enter;
              _error = '';
            }),
            child: const Text('Connect again'),
          ),
        ]);
    }
  }
}

extension on _HomePageState {
  Widget _pointerCard(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (_canDraw) {
      return Card(
        margin: const EdgeInsets.only(top: 16),
        child: ListTile(
          leading: const Icon(Icons.near_me, color: Colors.red),
          title: const Text('Pointer is on'),
          subtitle: Text('When $_agent points, a red arrow and circles appear on top of any app.'),
        ),
      );
    }
    return Card(
      margin: const EdgeInsets.only(top: 16),
      color: _ptrWanted ? cs.errorContainer : cs.secondaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(
            _ptrWanted ? '$_agent wants to show you where to tap' : 'Let $_agent show you where to tap',
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 6),
          const Text('Tap the button, find ScreenLink and turn on "Allow display over other apps". '
              'Then come back here. The agent still cannot tap or type on your phone.',
              style: TextStyle(fontSize: 13)),
          const SizedBox(height: 10),
          FilledButton.icon(
            onPressed: PointerOverlay.openSettings,
            icon: const Icon(Icons.near_me),
            label: const Text('Allow the pointer'),
          ),
        ]),
      ),
    );
  }
}

class _SafetyNote extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Card(
      color: Theme.of(context).colorScheme.secondaryContainer,
      child: const Padding(
        padding: EdgeInsets.all(12),
        child: Text(
          'Stay safe: only connect if you contacted our support yourself. Never share your screen with someone '
          'who called you unexpectedly. We will never ask you to show passwords, PINs, card numbers or one-time codes.',
          style: TextStyle(fontSize: 13),
        ),
      ),
    );
  }
}

class _SecurityCodeBox extends StatelessWidget {
  const _SecurityCodeBox({required this.code});

  final String code;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(children: [
          const Text('Security code'),
          const SizedBox(height: 6),
          Text(code, style: const TextStyle(fontSize: 30, letterSpacing: 3, fontFamily: 'monospace', fontWeight: FontWeight.w700)),
          const SizedBox(height: 6),
          Text('The agent may ask you to read this code. It must match the code on their screen.',
              textAlign: TextAlign.center, style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant, fontSize: 13)),
        ]),
      ),
    );
  }
}
