import 'dart:typed_data' show Endian;
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart';
import 'package:http/testing.dart';
import 'package:water_pump_app/pump/enrollment.dart';
import 'package:water_pump_app/pump/ble_link.dart';
import 'package:water_pump_app/pump/pump_link.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const id = '64e8334b5d40';
  final secret = 'ab' * 32;
  final nonce = '12' * 16;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  String? saved;
  late BlePumpLink link;
  late Uint8List bytes;
  late List<int> ops;
  late bool open;
  late int openAfter;
  late String pairingState;
  late int farChecks;
  String mac(String data) =>
      Hmac(sha256, List.filled(32, 171)).convert(utf8.encode(data)).toString();
  setUp(() {
    open = true;
    openAfter = 0;
    pairingState = 'discovery';
    farChecks = 0;
    saved = null;
    ops = [];
    messenger.setMockMethodCallHandler(Enrollment.channel, (call) async {
      switch (call.method) {
        case 'load':
          return saved;
        case 'delete':
          saved = null;
          return true;
        default:
          saved = call.arguments['key'];
          return true;
      }
    });
    link = BlePumpLink(
      address: 'ble://test',
      disconnect: () async {},
      pairingPoll: const Duration(milliseconds: 1),
      pairingTimeout: const Duration(milliseconds: 50),
      write: (value) async {
        bytes = value;
        ops.add(bytes.first);
      },
      read: () async {
        final tag = ByteData.sublistView(bytes).getUint32(1, Endian.little);
        if (bytes.first == 5) {
          if (openAfter > 0 && --openAfter == 0) open = true;
          return utf8.encode(
            jsonEncode({
              'tag': tag,
              'body': {
                'id': id,
                'nonce': nonce,
                'open': open,
                'pairing': open ? 'window' : pairingState,
              },
            }),
          );
        }
        if (bytes.first == 6 && farChecks > 0) {
          // Too far away: the controller closes for a moment, then reopens.
          farChecks--;
          open = false;
          pairingState = 'cooldown';
          openAfter = 3;
          return utf8.encode(
            jsonEncode({
              'tag': tag,
              'body': {'error': 'far'},
            }),
          );
        }
        final body = switch (bytes.first) {
          6 =>
            ops.where((e) => e == 6).length < 3
                ? {'samples': 1}
                : {'secret': secret},
          7 || 9 => {
            'ok':
                bytes.length == 49 &&
                Digest(bytes.sublist(17)).toString() == mac('ble:$id:$nonce'),
          },
          _ => {'error': 'locked'},
        };
        return utf8.encode(jsonEncode({'tag': tag, 'body': body}));
      },
    );
  });
  tearDown(() => messenger.setMockMethodCallHandler(Enrollment.channel, null));
  test('enroll, confirm possession, reconnect without enrollment', () async {
    final states = <String?>[];
    await link.authenticate(Enrollment(), id, states.add);
    expect(ops, [5, 6, 6, 6, 7]);
    expect(states, ['near', 'hold', 'hold', null]);
    open = false;
    ops.clear();
    await link.authenticate(Enrollment(), id, null);
    expect(ops, [5, 7]);
  });
  test('unknown phone cannot proceed while no window opens', () async {
    open = false;
    await expectLater(
      link.authenticate(Enrollment(), id, null),
      throwsA(isA<PumpRefused>()),
    );
    expect(ops, isNotEmpty);
    expect(ops.every((op) => op == 5), isTrue);
    expect(saved, isNull);
  });

  test('waits for the next pairing window and then enrolls', () async {
    open = false;
    openAfter = 3;
    final states = <String?>[];
    await link.authenticate(Enrollment(), id, states.add);

    expect(states, contains('waiting'));
    expect(ops.where((op) => op == 5).length, greaterThanOrEqualTo(3));
    expect(ops.where((op) => op == 6).length, 3);
    expect(saved, secret);
  });

  test('a key the controller no longer knows is replaced', () async {
    saved = 'cd' * 32;
    final states = <String?>[];
    await link.authenticate(Enrollment(), id, states.add);

    // The refused proof used up its challenge, so a new one comes first.
    expect(ops, [5, 7, 5, 6, 6, 6, 7]);
    expect(states.last, isNull);
    expect(saved, secret);
  });

  test(
    'asks for the phone to come closer after a failed closeness check',
    () async {
      farChecks = 1;
      final states = <String?>[];
      await link.authenticate(Enrollment(), id, states.add);

      expect(states, isNot(contains('waiting')));
      expect(states.where((step) => step == 'near').length, greaterThan(1));
      expect(states.last, isNull);
      expect(saved, secret);
    },
  );

  test('does not hold the link while the pump is running', () async {
    open = false;
    pairingState = 'pump';
    final states = <String?>[];
    await expectLater(
      link.authenticate(Enrollment(), id, states.add),
      throwsA(isA<PumpRefused>()),
    );
    expect(ops, [5]);
    expect(states, ['waiting', 'locked']);
    expect(saved, isNull);
  });
  test('unpair asks the controller to drop the key, then forgets it', () async {
    final keys = Enrollment();
    await link.authenticate(keys, id, null);
    expect(ops, [5, 6, 6, 6, 7]);

    await link.unpair();
    expect(ops.sublist(ops.length - 2), [5, 9]);

    await keys.forget();
    expect(saved, isNull);
    expect(keys.enrolled, isFalse);
  });

  test('wrong controller never receives a proof', () async {
    await expectLater(
      link.authenticate(Enrollment(), '3076f592073c', null),
      throwsA(isA<PumpRefused>()),
    );
    expect(ops, [5]);
  });
  test(
    'Wi-Fi signs the exact path and query, keeping secrets out of URLs',
    () async {
      final keys = Enrollment();
      await keys.save(id, secret);
      final http = HttpPumpLink(
        '192.168.4.1',
        enrollment: keys,
        client: MockClient((request) async {
          expect(request.headers['X-Pump'], 'direct');
          if (request.url.path == '/challenge') {
            return Response(jsonEncode({'nonce': nonce}), 200);
          }
          expect(
            request.headers['X-Proof'],
            mac('http:$id:$nonce:/sessions?after=8'),
          );
          return Response('{"sessions":[]}', 200);
        }),
      );
      expect(await http.sessionsAfter(8, deviceId: id), isEmpty);
    },
  );
  test('Wi-Fi proves the path when asking to unpair', () async {
    final keys = Enrollment();
    await keys.save(id, secret);
    final http = HttpPumpLink(
      '192.168.4.1',
      enrollment: keys,
      client: MockClient((request) async {
        if (request.url.path == '/challenge') {
          return Response(jsonEncode({'nonce': nonce}), 200);
        }
        expect(request.method, 'POST');
        expect(request.url.path, '/unpair');
        expect(request.headers['X-Proof'], mac('http:$id:$nonce:/unpair'));
        return Response('{"ok":true}', 200);
      }),
    );
    await http.unpair();
  });
}
