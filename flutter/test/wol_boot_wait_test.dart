// Custom build: 自動 Wake-on-LAN の照合と起動待ちのテスト。
//
// 直した不具合: 中継は母艦を name=mothership、label="母艦 (DESKTOP-AB12CD3)"、
// hostname=DESKTOP-AB12CD3 で返すのに、照合が name と label しか見ておらず、
// 起こす依頼が一度も出ていなかった。

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/common/wol_boot_wait.dart';

class _T {
  final String name;
  final String label;
  final String? hostname;
  const _T(this.name, this.label, this.hostname);
}

// 中継の /targets が返す形をまねた例（値は架空）
const _relayTargets = [
  _T('mothership', '母艦 (DESKTOP-AB12CD3)', 'DESKTOP-AB12CD3'),
  _T('MAC-0A0B0C', '192.0.2.10 (02:00:00:0A:0B:0C)', null),
  _T('MAC-0D0E0F', 'family-PC', 'family-PC'),
  _T('ROUTER', 'ROUTER', 'ROUTER'),
];

_T? _match(String hostname, [List<_T> targets = _relayTargets]) =>
    matchWolTarget<_T>(targets, hostname,
        name: (t) => t.name,
        label: (t) => t.label,
        targetHostname: (t) => t.hostname);

void main() {
  group('matchWolTarget', () {
    test('母艦はホスト名で見つかる', () {
      expect(_match('DESKTOP-AB12CD3')?.name, 'mothership');
    });

    test('大文字小文字とドメインの違いは無視する', () {
      expect(_match('desktop-ab12cd3.local')?.name, 'mothership');
      expect(_match('FAMILY-PC')?.name, 'MAC-0D0E0F');
    });

    test('ホスト名を持たない手設定の対象は name と label の完全一致で拾う', () {
      const targets = [_T('NAS', 'nas-box', null)];
      expect(_match('nas', targets)?.name, 'NAS');
      expect(_match('NAS-BOX', targets)?.name, 'NAS');
    });

    test('ラベルの一部が一致するだけでは選ばない', () {
      const targets = [_T('mothership', '母艦 (DESKTOP-AB12CD3)', null)];
      expect(_match('DESKTOP-AB12CD3', targets), isNull);
    });

    test('知らないホスト名や空のホスト名は null', () {
      expect(_match('LAPTOP-XYZ'), isNull);
      expect(_match(''), isNull);
      expect(_match('  '), isNull);
    });
  });

  group('WolBootWaiter', () {
    late List<String> calls;
    setUp(() => calls = []);

    WolBootWaiter waiter({
      WolCheck? check,
      Object? checkError,
      required List<bool> machineUp,
      required List<bool> peerOnline,
      void Function(WolBootWaiter w)? onSleep,
    }) {
      late WolBootWaiter w;
      var mi = 0, pi = 0;
      w = WolBootWaiter(
        check: () async {
          calls.add('check');
          if (checkError != null) throw checkError;
          return check;
        },
        wake: (n) async => calls.add('wake:$n'),
        isMachineUp: (n) async {
          calls.add('up?');
          return mi < machineUp.length ? machineUp[mi++] : machineUp.last;
        },
        isPeerOnline: () async {
          calls.add('online?');
          return pi < peerOnline.length ? peerOnline[pi++] : peerOnline.last;
        },
        sleep: (_) async => onSleep?.call(w),
        resendEveryTicks: 3,
        maxBootTicks: 10,
        maxStartTicks: 4,
      );
      return w;
    }

    test('稼働中なら起こさない', () async {
      final w = waiter(
          check: const WolCheck('mothership', true),
          machineUp: [true],
          peerOnline: [true]);
      expect(await w.run(), WolWaitResult.notNeeded);
      expect(calls, ['check']);
    });

    test('中継が知らない接続先なら何もしない', () async {
      final w = waiter(check: null, machineUp: [true], peerOnline: [true]);
      expect(await w.run(), WolWaitResult.notNeeded);
      expect(calls, ['check']);
    });

    test('中継に届かなくても接続は止めない', () async {
      final w = waiter(
          checkError: Exception('timeout'),
          machineUp: [true],
          peerOnline: [true]);
      expect(await w.run(), WolWaitResult.notNeeded);
    });

    test('止まっていたら起こし、PC と RustDesk の両方を待つ', () async {
      final w = waiter(
          check: const WolCheck('mothership', false),
          machineUp: [false, true],
          peerOnline: [false, false, true]);
      final phases = <WolWaitPhase>[];
      w.onChange = () => phases.add(w.phase);
      expect(await w.run(), WolWaitResult.ready);
      expect(calls, [
        'check',
        'wake:mothership',
        'up?',
        'up?',
        'online?',
        'online?',
        'online?',
      ]);
      expect(phases, [
        WolWaitPhase.booting,
        WolWaitPhase.startingRustDesk,
        WolWaitPhase.done,
      ]);
    });

    test('起動に時間がかかるときは魔法パケットを送り直す', () async {
      final w = waiter(
          check: const WolCheck('mothership', false),
          machineUp: [false, false, false, false, true],
          peerOnline: [true]);
      expect(await w.run(), WolWaitResult.ready);
      expect(calls.where((c) => c == 'wake:mothership').length, 2);
    });

    test('PC が起きなければ時間切れ', () async {
      final w = waiter(
          check: const WolCheck('mothership', false),
          machineUp: [false],
          peerOnline: [true]);
      expect(await w.run(), WolWaitResult.timedOut);
      expect(calls.where((c) => c == 'up?').length, 10);
      expect(calls, isNot(contains('online?')));
    });

    test('RustDesk が ID サーバーに載らなければ時間切れ', () async {
      final w = waiter(
          check: const WolCheck('mothership', false),
          machineUp: [true],
          peerOnline: [false]);
      expect(await w.run(), WolWaitResult.timedOut);
      expect(calls.where((c) => c == 'online?').length, 4);
    });

    test('途中でやめたら cancelled で止まる', () async {
      var sleeps = 0;
      final w = waiter(
          check: const WolCheck('mothership', false),
          machineUp: [false],
          peerOnline: [true],
          onSleep: (w) {
            if (++sleeps == 2) w.cancel();
          });
      expect(await w.run(), WolWaitResult.cancelled);
      expect(calls.where((c) => c == 'up?').length, 1);
    });
  });
}
