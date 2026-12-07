// Minimal PeerJS-compatible client for Flutter.
//
// Speaks the same signalling protocol as PeerJS 1.5 (used by admin.html), so the
// admin panel sees this app exactly like the web page:
//   * one DATA connection (serialization "json") for control messages
//   * one MEDIA connection carrying the phone screen (sent only, never received)

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'config.dart';

String randomToken(int length) {
  const chars = 'abcdefghijklmnopqrstuvwxyz0123456789';
  final r = Random.secure();
  return List.generate(length, (_) => chars[r.nextInt(chars.length)]).join();
}

/// WebSocket connection to the PeerJS server.
class Signaling {
  Signaling(this.id);

  final String id;
  final String _token = randomToken(16);
  WebSocketChannel? _channel;
  Timer? _heartbeat;
  final Completer<void> _opened = Completer<void>();

  void Function(Map<String, dynamic> msg)? onMessage;
  void Function(String reason)? onClosed;

  Future<void> connect() {
    final uri = Uri.parse('wss://$kPeerHost:$kPeerPort${kPeerPath}peerjs'
        '?key=$kPeerKey&id=$id&token=$_token&version=1.5.4');
    _channel = WebSocketChannel.connect(uri);
    _channel!.stream.listen(
      (raw) {
        Map<String, dynamic> msg;
        try {
          msg = jsonDecode(raw as String) as Map<String, dynamic>;
        } catch (_) {
          return;
        }
        final type = msg['type'];
        if (type == 'OPEN') {
          if (!_opened.isCompleted) _opened.complete();
          return;
        }
        if (type == 'ID-TAKEN' || type == 'INVALID-KEY' || type == 'ERROR') {
          if (!_opened.isCompleted) _opened.completeError(type.toString());
          onClosed?.call(type.toString());
          return;
        }
        onMessage?.call(msg);
      },
      onError: (Object e) {
        if (!_opened.isCompleted) _opened.completeError('network');
        onClosed?.call('network');
      },
      onDone: () => onClosed?.call('closed'),
    );
    _heartbeat = Timer.periodic(const Duration(seconds: 5), (_) => send({'type': 'HEARTBEAT'}));
    return _opened.future.timeout(const Duration(seconds: 15));
  }

  void send(Map<String, dynamic> msg) {
    try {
      _channel?.sink.add(jsonEncode(msg));
    } catch (_) {}
  }

  void close() {
    _heartbeat?.cancel();
    try {
      _channel?.sink.close();
    } catch (_) {}
  }
}

/// One link to the admin panel: control channel + optional screen stream.
class PeerLink {
  PeerLink(this.sig, this.remoteId);

  final Signaling sig;
  final String remoteId;

  RTCPeerConnection? _dataPc;
  RTCDataChannel? _dc;
  String _dataId = '';
  bool _dataRemoteSet = false;
  final List<RTCIceCandidate> _dataPending = [];

  RTCPeerConnection? _mediaPc;
  String _mediaId = '';
  bool _mediaRemoteSet = false;
  final List<RTCIceCandidate> _mediaPending = [];

  void Function()? onOpen;
  void Function(Map<String, dynamic> data)? onData;
  void Function()? onClose;
  void Function(String reason)? onError;
  void Function(RTCIceConnectionState state)? onMediaState;

  bool _closed = false;

  /// Feed every message from [Signaling.onMessage] here.
  Future<void> handle(Map<String, dynamic> msg) async {
    final type = msg['type'];
    final payload = (msg['payload'] is Map) ? Map<String, dynamic>.from(msg['payload'] as Map) : <String, dynamic>{};
    final cid = payload['connectionId'];
    switch (type) {
      case 'ANSWER':
        final sdp = Map<String, dynamic>.from(payload['sdp'] as Map);
        final desc = RTCSessionDescription(sdp['sdp'] as String?, sdp['type'] as String?);
        if (cid == _dataId && _dataPc != null) {
          await _dataPc!.setRemoteDescription(desc);
          _dataRemoteSet = true;
          for (final c in _dataPending) {
            await _dataPc!.addCandidate(c);
          }
          _dataPending.clear();
        } else if (cid == _mediaId && _mediaPc != null) {
          await _mediaPc!.setRemoteDescription(desc);
          _mediaRemoteSet = true;
          for (final c in _mediaPending) {
            await _mediaPc!.addCandidate(c);
          }
          _mediaPending.clear();
        }
        break;
      case 'CANDIDATE':
        final c = Map<String, dynamic>.from(payload['candidate'] as Map);
        final cand = RTCIceCandidate(
          c['candidate'] as String?,
          c['sdpMid'] as String?,
          (c['sdpMLineIndex'] as num?)?.toInt(),
        );
        if (cid == _dataId && _dataPc != null) {
          if (_dataRemoteSet) {
            await _dataPc!.addCandidate(cand);
          } else {
            _dataPending.add(cand);
          }
        } else if (cid == _mediaId && _mediaPc != null) {
          if (_mediaRemoteSet) {
            await _mediaPc!.addCandidate(cand);
          } else {
            _mediaPending.add(cand);
          }
        }
        break;
      case 'EXPIRE':
        // The admin panel with this code is not online
        onError?.call('peer-unavailable');
        break;
      case 'LEAVE':
        if (msg['src'] == remoteId) _fireClose();
        break;
    }
  }

  void _sendCandidate(RTCIceCandidate c, String kind, String connectionId) {
    if (c.candidate == null) return;
    sig.send({
      'type': 'CANDIDATE',
      'payload': {
        'candidate': {'candidate': c.candidate, 'sdpMid': c.sdpMid, 'sdpMLineIndex': c.sdpMLineIndex},
        'type': kind,
        'connectionId': connectionId,
      },
      'dst': remoteId,
    });
  }

  /// Opens the control channel. [metadata] reaches the admin as conn.metadata.
  Future<void> openData(Map<String, dynamic> metadata) async {
    _dataId = 'dc_${randomToken(14)}';
    final id = _dataId;
    _dataPc = await createPeerConnection(iceConfig());
    _dataPc!.onIceCandidate = (c) => _sendCandidate(c, 'data', id);
    _dataPc!.onIceConnectionState = (s) {
      if (s == RTCIceConnectionState.RTCIceConnectionStateFailed) onError?.call('network');
    };

    final init = RTCDataChannelInit()..ordered = true;
    _dc = await _dataPc!.createDataChannel(id, init);
    _dc!.onDataChannelState = (state) {
      if (state == RTCDataChannelState.RTCDataChannelOpen) onOpen?.call();
      if (state == RTCDataChannelState.RTCDataChannelClosed) _fireClose();
    };
    _dc!.onMessage = (m) {
      try {
        final text = m.isBinary ? utf8.decode(m.binary) : m.text;
        final data = jsonDecode(text);
        if (data is Map) onData?.call(Map<String, dynamic>.from(data));
      } catch (_) {}
    };

    final offer = await _dataPc!.createOffer({});
    await _dataPc!.setLocalDescription(offer);
    sig.send({
      'type': 'OFFER',
      'payload': {
        'sdp': {'type': offer.type, 'sdp': offer.sdp},
        'type': 'data',
        'connectionId': id,
        'label': id,
        'reliable': true,
        'serialization': 'json',
        'metadata': metadata,
        'browser': 'screenlink-android',
      },
      'dst': remoteId,
    });
  }

  /// Sends a control message (PeerJS "json" serialization = UTF-8 JSON bytes).
  void send(Map<String, dynamic> data) {
    final dc = _dc;
    if (dc == null || dc.state != RTCDataChannelState.RTCDataChannelOpen) return;
    final bytes = Uint8List.fromList(utf8.encode(jsonEncode(data)));
    dc.send(RTCDataChannelMessage.fromBinary(bytes));
  }

  /// Starts sending the screen to the admin (a PeerJS "media" call).
  Future<void> startMedia(MediaStream stream, Map<String, dynamic> metadata) async {
    await stopMedia();
    _mediaId = 'mc_${randomToken(14)}';
    final id = _mediaId;
    _mediaPc = await createPeerConnection(iceConfig());
    _mediaPc!.onIceCandidate = (c) => _sendCandidate(c, 'media', id);
    _mediaPc!.onIceConnectionState = (s) => onMediaState?.call(s);
    for (final track in stream.getTracks()) {
      await _mediaPc!.addTrack(track, stream);
    }
    final offer = await _mediaPc!.createOffer({});
    await _mediaPc!.setLocalDescription(offer);
    sig.send({
      'type': 'OFFER',
      'payload': {
        'sdp': {'type': offer.type, 'sdp': offer.sdp},
        'type': 'media',
        'connectionId': id,
        'metadata': metadata,
        'browser': 'screenlink-android',
      },
      'dst': remoteId,
    });
  }

  Future<void> stopMedia() async {
    final pc = _mediaPc;
    _mediaPc = null;
    _mediaId = '';
    _mediaRemoteSet = false;
    _mediaPending.clear();
    if (pc != null) {
      try {
        await pc.close();
      } catch (_) {}
    }
  }

  /// Code computed from the encryption keys of the control connection.
  /// Same algorithm as admin.html — if someone is in the middle, the codes differ.
  Future<String> securityCode() async {
    final pc = _dataPc;
    if (pc == null) return '';
    for (var i = 0; i < 40; i++) {
      final l = await pc.getLocalDescription();
      final r = await pc.getRemoteDescription();
      if (l != null && r != null) {
        String fp(String? sdp) {
          final m = RegExp(r'a=fingerprint:\S+ ([0-9A-Fa-f:]+)').firstMatch(sdp ?? '');
          return (m?.group(1) ?? '').toUpperCase();
        }

        final parts = [fp(l.sdp), fp(r.sdp)]..sort();
        if (parts[0].isEmpty || parts[1].isEmpty) return '';
        final h = sha256.convert(utf8.encode(parts.join('|'))).bytes;
        final n = (h[0] << 24) + (h[1] << 16) + (h[2] << 8) + h[3];
        final s = (n % 100000000).toString().padLeft(8, '0');
        return '${s.substring(0, 4)} ${s.substring(4)}';
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return '';
  }

  void _fireClose() {
    if (_closed) return;
    _closed = true;
    onClose?.call();
  }

  Future<void> close() async {
    _closed = true;
    await stopMedia();
    try {
      await _dc?.close();
    } catch (_) {}
    try {
      await _dataPc?.close();
    } catch (_) {}
    _dc = null;
    _dataPc = null;
  }
}
