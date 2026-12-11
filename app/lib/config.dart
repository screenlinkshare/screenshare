// ===== Settings — must match admin.html / index.html =====

/// Same PREFIX as in admin.html and index.html.
const String kPrefix = 'screenlink-demo-7k2';

/// App name shown in the app and in the "sharing" notification.
const String kAppName = 'ScreenLink';

/// TURN servers (same values as TURN_SERVERS in admin.html / index.html).
/// Example:
///   {'urls': 'turn:standard.relay.metered.ca:80', 'username': 'XXXX', 'credential': 'YYYY'},
const List<Map<String, dynamic>> kTurnServers = [
];

/// true = video only through TURN (hides real IP addresses). Needs kTurnServers.
const bool kRelayOnly = false;

/// PeerJS server — the same free public server the website uses.
const String kPeerHost = '0.peerjs.com';
const int kPeerPort = 443;
const String kPeerPath = '/';
const String kPeerKey = 'peerjs';

Map<String, dynamic> iceConfig() => {
      'iceServers': [
        {'urls': 'stun:stun.l.google.com:19302'},
        {'urls': 'stun:stun.cloudflare.com:3478'},
        ...kTurnServers,
      ],
      'iceTransportPolicy': (kRelayOnly && kTurnServers.isNotEmpty) ? 'relay' : 'all',
      'sdpSemantics': 'unified-plan',
    };

/// Team server: the app connects only to codes created in the real admin panel.
/// (Same values as CHECK_URL / CHECK_KEY in index.html. Empty = no check.)
const String kCodeCheckUrl = 'https://zwixxyaodkgzhrhfoyfy.supabase.co/rest/v1/rpc/code_ok';
const String kCodeCheckKey = 'sb_publishable_CLst5OfH2RxxJNueFUwhrA_8gXAoxhK';
