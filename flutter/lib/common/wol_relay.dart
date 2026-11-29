// Custom build: Wake-on-LAN through an always-on relay PC (see
// scripts/ops/wol_relay.py in the algo_trader repo). The relay learns the
// MAC addresses of the PCs on its LAN once, and this client only needs the
// relay address (host:port, reachable over Tailscale).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import 'package:http/http.dart' as http;

import '../common.dart';
import '../consts.dart';
import '../models/platform_model.dart';
import 'wol_boot_wait.dart';

/// 中継が 200 以外や ok=false を返したとき。404 は「その名前の対象はない」。
class WolRelayException implements Exception {
  final int statusCode;
  final String message;
  WolRelayException(this.statusCode, this.message);
  @override
  String toString() => message;
}

class WolTarget {
  final String name;
  final String label;
  final String mac;
  final String? lastIp;
  final String? source;
  final String? hostname;
  final String? learnedAt;
  final bool up;

  WolTarget({
    required this.name,
    required this.label,
    required this.mac,
    this.lastIp,
    this.source,
    this.hostname,
    this.learnedAt,
    this.up = false,
  });

  /// The relay's LAN sweep lists every ARP neighbour, so most entries are
  /// phones, TVs and the router -- nothing worth sending a magic packet to.
  /// A target is worth showing when it was configured by hand or when the
  /// sweep at least resolved a name for it.
  bool get isNamed =>
      source == 'config' || (hostname != null && hostname!.isNotEmpty);

  factory WolTarget.fromJson(Map<String, dynamic> j) => WolTarget(
        name: (j['name'] ?? '') as String,
        label: (j['label'] ?? j['name'] ?? '') as String,
        mac: (j['mac'] ?? '') as String,
        lastIp: j['last_ip'] as String?,
        source: j['source'] as String?,
        hostname: j['hostname'] as String?,
        learnedAt: j['learned_at'] as String?,
        up: j['up'] == true,
      );
}

class WolRelay {
  static const Duration _timeout = Duration(seconds: 8);

  /// A Japanese IME types "１００．７７．７０．６１：５０５５" for what looks like
  /// an address, and Uri.parse then throws FormatException on the fullwidth
  /// digits, dots and colon. Fold U+FF01..U+FF5E back onto ASCII and drop the
  /// spaces an IME likes to leave behind, so the field accepts what the phone
  /// actually produces.
  static String normalizeAddress(String v) {
    final sb = StringBuffer();
    for (final rune in v.runes) {
      if (rune >= 0xFF01 && rune <= 0xFF5E) {
        sb.writeCharCode(rune - 0xFF01 + 0x21);
      } else if (rune == 0x3000) {
        // ideographic space: drop it like the ASCII ones below
      } else {
        sb.writeCharCode(rune);
      }
    }
    return sb.toString().replaceAll(RegExp(r'\s'), '');
  }

  /// Relay address as "host:port". Falls back to [kDefaultWolRelay],
  /// which is empty unless this build hardcodes one.
  static String get address {
    final v =
        normalizeAddress(bind.mainGetLocalOption(key: kOptionCustomWolRelay));
    return v.isEmpty ? kDefaultWolRelay : v;
  }

  static bool get isConfigured => address.isNotEmpty;

  static Future<void> setAddress(String v) => bind.mainSetLocalOption(
      key: kOptionCustomWolRelay, value: normalizeAddress(v));

  static Uri _uri(String path, [Map<String, String>? query]) {
    final addr = address;
    if (addr.isEmpty) {
      throw Exception('no WoL relay configured (Settings > Wake-on-LAN)');
    }
    return Uri.parse('http://$addr$path')
        .replace(queryParameters: query == null || query.isEmpty ? null : query);
  }

  static Map<String, dynamic> _decode(http.Response r) {
    final j = jsonDecode(utf8.decode(r.bodyBytes));
    if (j is! Map<String, dynamic>) {
      throw WolRelayException(r.statusCode, 'unexpected response');
    }
    if (r.statusCode != 200 || j['ok'] != true) {
      throw WolRelayException(
          r.statusCode, j['error']?.toString() ?? 'HTTP ${r.statusCode}');
    }
    return j;
  }

  static List<WolTarget> _targetsOf(Map<String, dynamic> j) =>
      ((j['targets'] ?? []) as List)
          .map((e) => WolTarget.fromJson(e as Map<String, dynamic>))
          .toList();

  /// List the targets the relay knows (with an "up" probe per target).
  ///
  /// 中継は対象ごとに 3 つのポートへ TCP で探りを入れるため、止まっている
  /// 機器が多いと応答まで 7 秒以上かかる。以前の 8 秒ではほぼ毎回時間切れに
  /// なっていたので長めにし、接続のたびには呼ばない（[checkByHostname]）。
  static Future<List<WolTarget>> targets() async {
    final r = await http
        .get(_uri('/targets'))
        .timeout(const Duration(seconds: 20));
    return _targetsOf(_decode(r));
  }

  /// Ask the relay to re-scan its LAN (only needed when a PC was added).
  static Future<List<WolTarget>> rescan() async {
    final r = await http
        .post(_uri('/scan'))
        .timeout(const Duration(seconds: 30));
    return _targetsOf(_decode(r));
  }

  /// Find a learned target by the peer's hostname (case-insensitive).
  static Future<WolTarget?> findByHostname(String hostname) async =>
      matchWolTarget<WolTarget>(await targets(), hostname,
          name: (t) => t.name,
          label: (t) => t.label,
          targetHostname: (t) => t.hostname);

  /// Wake by relay target name or by raw MAC. Returns the packet count sent.
  static Future<int> wake({String? name, String? mac}) async {
    final uri = name != null
        ? _uri('/wake/${Uri.encodeComponent(name)}')
        : _uri('/wake', {'mac': mac ?? ''});
    final r = await http.post(uri).timeout(_timeout);
    return (_decode(r)['sent'] ?? 0) as int;
  }

  static Future<bool> isUp(String name) async {
    final r = await http
        .get(_uri('/status/${Uri.encodeComponent(name)}'))
        .timeout(_timeout);
    return _decode(r)['up'] == true;
  }

  // ---- ホスト名から中継の対象名への対応（端末に覚えておく）

  static Map<String, String> _loadNameCache() {
    try {
      final j =
          jsonDecode(bind.mainGetLocalOption(key: kOptionCustomWolTargets));
      if (j is Map) {
        return j.map((k, v) => MapEntry(k.toString(), v.toString()));
      }
    } catch (_) {}
    return {};
  }

  static Future<void> _saveNameCache(Map<String, String> m) =>
      bind.mainSetLocalOption(
          key: kOptionCustomWolTargets, value: jsonEncode(m));

  /// 接続先のホスト名から中継の対象を引き、稼働中かどうかを返す。
  /// 中継が知らない接続先なら null。
  ///
  /// 一度対応が分かった接続先は対象名を覚えておき、次からは速い
  /// /status/<name> だけで済ませる。中継側で名前が変わって 404 が返ったら
  /// 覚えた対応を捨てて一覧から引き直す。
  static Future<WolCheck?> checkByHostname(String hostname) async {
    final key = wolShortHost(hostname);
    if (key.isEmpty) return null;
    final cache = _loadNameCache();
    final cached = cache[key];
    if (cached != null) {
      try {
        return WolCheck(cached, await isUp(cached));
      } on WolRelayException catch (e) {
        if (e.statusCode != 404) rethrow;
        cache.remove(key);
        await _saveNameCache(cache);
      }
    }
    final t = await findByHostname(hostname);
    if (t == null) return null;
    cache[key] = t.name;
    await _saveNameCache(cache);
    return WolCheck(t.name, t.up);
  }

  // ---- 接続前の自動 Wake-on-LAN

  static String _peerHostname(String id) {
    try {
      final j = jsonDecode(bind.mainGetPeerSync(id: id));
      if (j is Map) {
        return (j['info']?['hostname'] ?? j['hostname'] ?? '').toString();
      }
    } catch (_) {}
    return '';
  }

  /// ID サーバーに接続先が載っているかを一度だけ問い合わせる。
  static Future<bool> _isPeerOnline(String id) async {
    const event = 'callback_query_onlines';
    const handler = 'WolRelayBootWait';
    final done = Completer<bool>();
    platformFFI.registerEventHandler(event, handler, (evt) async {
      if (done.isCompleted) return;
      List<String> ids(dynamic v) => v is String ? v.split(',') : const [];
      if (ids(evt['onlines']).contains(id)) {
        done.complete(true);
      } else if (ids(evt['offlines']).contains(id)) {
        done.complete(false);
      }
    }, replace: true);
    try {
      await bind.queryOnlines(ids: [id]);
      return await done.future
          .timeout(const Duration(seconds: 3), onTimeout: () => false);
    } finally {
      platformFFI.unregisterEventHandler(event, handler);
    }
  }

  /// Custom build: 接続の前に呼ぶ。接続先が止まっていれば中継経由で起こし、
  /// RustDesk が ID サーバーに載るまで待つ。続けて接続してよければ true、
  /// 利用者が待つのをやめたら false。
  ///
  /// 以前は起こす依頼を投げるだけで接続を始めていたため、起動中の PC に
  /// つなぎにいって失敗していた。稼働中、中継が知らない、中継に届かない
  /// ときは何も表示せずにすぐ true を返す。
  static Future<bool> wakeAndWaitForPeer(String id) async {
    if (!isConfigured) return true;
    final hostname = _peerHostname(id);
    if (hostname.isEmpty) return true;

    final waiter = WolBootWaiter(
      check: () => checkByHostname(hostname),
      wake: (name) async {
        final n = await wake(name: name);
        debugPrint('auto WoL: sent $n packets to $name for $id');
      },
      isMachineUp: isUp,
      isPeerOnline: () => _isPeerOnline(id),
    );
    final run = waiter.run();

    // 稼働中の確認は覚えた対象名なら一瞬で終わるので、そのときは何も出さない。
    final quick = await Future.any([
      run.then((_) => true),
      Future.delayed(const Duration(milliseconds: 800), () => false),
    ]);
    if (quick) {
      return _afterWait(await run, hostname);
    }

    bool? proceed;
    try {
      proceed = await gFFI.dialogManager.show<bool>((setState, close, context) {
        waiter.onChange = () {
          if (waiter.phase == WolWaitPhase.done) {
            close(true);
          } else {
            setState(() {});
          }
        };
        // ダイアログを出すまでの間に待ち終えていたら、すぐ閉じる。
        if (waiter.phase == WolWaitPhase.done) {
          Future.microtask(() => close(true));
        }
        void cancel() {
          waiter.cancel();
          close(false);
        }

        return CustomAlertDialog(
          title: const Text('接続先を起こしています'),
          content: _BootWaitContent(hostname: hostname, phase: waiter.phase),
          actions: [
            dialogButton('やめる', onPressed: cancel, isOutline: true),
            dialogButton('すぐ接続', onPressed: () {
              waiter.cancel();
              close(true);
            }),
          ],
          onCancel: cancel,
        );
      });
    } catch (e) {
      // ダイアログを出せない画面。起こす依頼は出ているので、待たずに進む。
      debugPrint('auto WoL: cannot show the wait dialog: $e');
      waiter.cancel();
      return true;
    } finally {
      waiter.onChange = null;
    }
    if (proceed != true) {
      waiter.cancel();
      return false;
    }
    if (waiter.isCancelled) return true; // 「すぐ接続」
    return _afterWait(await run, hostname);
  }

  static bool _afterWait(WolWaitResult r, String hostname) {
    debugPrint('auto WoL for $hostname: $r');
    if (r == WolWaitResult.timedOut) {
      showToast('$hostname の起動を確かめられませんでした。このまま接続します');
    }
    return r != WolWaitResult.cancelled;
  }
  /// Send a magic packet from this device directly (works only when the
  /// phone is on the same LAN as the target, e.g. home Wi-Fi).
  static Future<int> sendMagicPacketDirect(String mac, {int repeat = 3}) async {
    final hex = mac.replaceAll(RegExp(r'[^0-9A-Fa-f]'), '');
    if (hex.length != 12) throw Exception('invalid MAC: $mac');
    final macBytes = List<int>.generate(
        6, (i) => int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16));
    final packet = <int>[...List.filled(6, 0xff)];
    for (var i = 0; i < 16; i++) {
      packet.addAll(macBytes);
    }
    final sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    try {
      sock.broadcastEnabled = true;
      var sent = 0;
      for (var i = 0; i < repeat; i++) {
        sent += sock.send(packet, InternetAddress('255.255.255.255'), 9) > 0 ? 1 : 0;
      }
      return sent;
    } finally {
      sock.close();
    }
  }
}

/// 起動待ちダイアログの本文。経過秒数は自分で数える。
class _BootWaitContent extends StatefulWidget {
  final String hostname;
  final WolWaitPhase phase;

  const _BootWaitContent({required this.hostname, required this.phase});

  @override
  State<_BootWaitContent> createState() => _BootWaitContentState();
}

class _BootWaitContentState extends State<_BootWaitContent> {
  final _since = Stopwatch()..start();
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  String get _message {
    switch (widget.phase) {
      case WolWaitPhase.checking:
        return '${widget.hostname} の状態を確かめています';
      case WolWaitPhase.booting:
        return '${widget.hostname} は止まっていたので起動しています';
      case WolWaitPhase.startingRustDesk:
        return '${widget.hostname} が起動しました。RustDesk の準備を待っています';
      case WolWaitPhase.done:
        return '接続します';
    }
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        const SizedBox(
            width: 24,
            height: 24,
            child: CircularProgressIndicator(strokeWidth: 3)),
        const SizedBox(width: 16),
        Expanded(child: Text('$_message\n（${_since.elapsed.inSeconds} 秒）')),
      ],
    );
  }
}
