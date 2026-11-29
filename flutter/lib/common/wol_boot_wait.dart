// Custom build: 自動 Wake-on-LAN の判定部分。
//
// FFI にも中継の HTTP にも触らない部分だけをここに置き、テストから直接
// 動かせるようにしている。実際の通信とダイアログは wol_relay.dart にある。

/// ホスト名を比較用にそろえる。"DESKTOP-AB12CD3.local" と "desktop-ab12cd3"
/// を同じものとして扱う。
String wolShortHost(String? hostname) =>
    (hostname ?? '').trim().split('.').first.toUpperCase();

/// 中継が返す対象の一覧から、接続先のホスト名に当たるものを選ぶ。
///
/// 中継は母艦を name=mothership、label="母艦 (DESKTOP-AB12CD3)"、
/// hostname=DESKTOP-AB12CD3 として返す。以前は name と label だけを比べていた
/// ため、母艦がいつまでも見つからず、起こす依頼が一度も出ていなかった。
/// hostname を先に比べ、name と label の完全一致は手で設定した対象の予備にする。
T? matchWolTarget<T>(
  Iterable<T> targets,
  String hostname, {
  required String Function(T) name,
  required String Function(T) label,
  required String? Function(T) targetHostname,
}) {
  final h = wolShortHost(hostname);
  if (h.isEmpty) return null;
  for (final t in targets) {
    if (wolShortHost(targetHostname(t)) == h) return t;
  }
  for (final t in targets) {
    if (name(t).trim().toUpperCase() == h ||
        label(t).trim().toUpperCase() == h) {
      return t;
    }
  }
  return null;
}

/// 中継に問い合わせた結果。
class WolCheck {
  final String name;
  final bool up;
  const WolCheck(this.name, this.up);
}

enum WolWaitPhase {
  /// 中継に接続先の状態を問い合わせている
  checking,

  /// 魔法パケットを送り、PC が起き上がるのを待っている
  booting,

  /// PC は応答したので、RustDesk が ID サーバーに登録されるのを待っている
  startingRustDesk,

  /// 待つ必要がない（稼働中、中継が知らない、中継に届かない）か、待ち終えた
  done,
}

enum WolWaitResult {
  /// 起こさなかった（稼働中、中継が知らない、中継に届かない）
  notNeeded,

  /// 起こして、RustDesk が使えるようになった
  ready,

  /// 起こしたが、時間内に起動を確かめられなかった
  timedOut,

  /// 利用者が待つのをやめた
  cancelled,
}

/// 「止まっていたら起こして、起動を待つ」の流れ。
///
/// 通信はすべて関数で受け取る。各段階の待ち時間は [interval] を単位にした
/// 回数で数えるので、テストでは [sleep] を空にすれば一瞬で最後まで進む。
class WolBootWaiter {
  final Future<WolCheck?> Function() check;
  final Future<void> Function(String name) wake;
  final Future<bool> Function(String name) isMachineUp;
  final Future<bool> Function() isPeerOnline;
  final Future<void> Function(Duration) sleep;

  final Duration interval;

  /// 起動中にこの回数ごとに魔法パケットを送り直す（取りこぼし対策）
  final int resendEveryTicks;

  /// PC が応答するまで待つ回数の上限
  final int maxBootTicks;

  /// PC の応答から RustDesk の登録まで待つ回数の上限
  final int maxStartTicks;

  WolBootWaiter({
    required this.check,
    required this.wake,
    required this.isMachineUp,
    required this.isPeerOnline,
    Future<void> Function(Duration)? sleep,
    this.interval = const Duration(seconds: 3),
    // 1 回の確認は、止まっている PC への探り（最大 3.6 秒）と間隔の 3 秒で
    // 6〜7 秒かかる。起動は約 3 分、RustDesk の登録は約 1 分で見切る。
    this.resendEveryTicks = 10,
    this.maxBootTicks = 30,
    this.maxStartTicks = 20,
  }) : sleep = sleep ?? Future.delayed;

  WolWaitPhase _phase = WolWaitPhase.checking;
  WolWaitPhase get phase => _phase;

  bool _cancelled = false;
  bool get isCancelled => _cancelled;

  /// 段階が変わるたびに呼ばれる（ダイアログの表示を更新するため）
  void Function()? onChange;

  void cancel() => _cancelled = true;

  void _setPhase(WolWaitPhase p) {
    _phase = p;
    onChange?.call();
  }

  WolWaitResult _finish(WolWaitResult r) {
    _setPhase(WolWaitPhase.done);
    return _cancelled ? WolWaitResult.cancelled : r;
  }

  Future<WolWaitResult> run() async {
    WolCheck? c;
    try {
      c = await check();
    } catch (_) {
      // 中継に届かない。MAC は中継にしかないので、ここでできることはない。
      c = null;
    }
    if (c == null || c.up) return _finish(WolWaitResult.notNeeded);
    if (_cancelled) return _finish(WolWaitResult.cancelled);

    try {
      await wake(c.name);
    } catch (_) {
      return _finish(WolWaitResult.notNeeded);
    }
    _setPhase(WolWaitPhase.booting);

    var up = false;
    for (var tick = 1; tick <= maxBootTicks && !_cancelled; tick++) {
      await sleep(interval);
      if (_cancelled) break;
      try {
        up = await isMachineUp(c.name);
      } catch (_) {
        up = false;
      }
      if (up) break;
      if (tick % resendEveryTicks == 0) {
        try {
          await wake(c.name);
        } catch (_) {}
      }
    }
    if (_cancelled) return _finish(WolWaitResult.cancelled);
    if (!up) return _finish(WolWaitResult.timedOut);

    // 中継の「応答あり」は SMB や RDP のポートでも立つので、RustDesk の
    // サービスがまだ起きていないことがある。ID サーバーに載るまで待つ。
    _setPhase(WolWaitPhase.startingRustDesk);
    for (var tick = 0; tick < maxStartTicks && !_cancelled; tick++) {
      try {
        if (await isPeerOnline()) return _finish(WolWaitResult.ready);
      } catch (_) {}
      if (_cancelled) break;
      await sleep(interval);
    }
    return _finish(
        _cancelled ? WolWaitResult.cancelled : WolWaitResult.timedOut);
  }
}
