import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:water_pump_app/pump/ble_link.dart';
import 'package:water_pump_app/pump/pump_link.dart';

void main() {
  final packets = <ByteData>[];
  var closed = false;
  var stale = false;
  var refuse = false;
  late BlePumpLink link;
  setUp(() {
    packets.clear();
    closed = stale = refuse = false;
    link = BlePumpLink(
      address: 'ble://fixture',
      write: (data) async {
        packets.add(ByteData.sublistView(data));
      },
      disconnect: () async {
        closed = true;
      },
      read: () async {
        final packet = packets.last;
        final op = packet.getUint8(0);
        final tag = packet.getUint32(1, Endian.little);
        final after = packet.getUint32(5, Endian.little);
        final body = refuse
            ? {'error': 'stale'}
            : op == 3
            ? {
                'sessions': [
                  for (int i = after + 1; i <= 6 && i <= after + 4; i++)
                    {'id': i, 'duration_s': 120, 'end': 'user'},
                ],
              }
            : {
                'device': 'waterpump',
                'id': 'board',
                'running': op == 1,
                'session': op == 1 ? 91 : null,
                'elapsed_s': 0,
                'limit_s': 900,
                'uptime_s': 555,
              };
        final data = jsonEncode({'tag': stale ? tag - 1 : tag, 'body': body});
        stale = false;
        return Uint8List.fromList(utf8.encode(data));
      },
    );
  });

  test('delayed reply is ignored without resending Start', () async {
    stale = true;
    final answer = await link.start(
      now: DateTime.fromMillisecondsSinceEpoch(1710000000000),
      limit: const Duration(minutes: 15),
      uptime: const Duration(seconds: 555),
    );
    expect(answer.fillId, 91);
    final frame = packets.single;
    expect(frame.lengthInBytes, 17);
    expect(frame.getUint8(0), 1);
    expect(frame.getUint32(5, Endian.little), 1710000000);
    expect(frame.getUint32(9, Endian.little), 900);
    expect(frame.getUint32(13, Endian.little), 555);
  });
  test('Stop can pass a history sync and names the active session', () async {
    final history = link.sessionsAfter(0, deviceId: 'board');
    final stop = await link.stop(fillId: 91);
    expect(stop.running, false);
    expect((await history).map((f) => f.id), [1, 2, 3, 4, 5, 6]);
    expect(packets.map((p) => p.getUint8(0)), [3, 2, 3]);
    expect(packets.map((p) => p.getUint32(5, Endian.little)), [0, 91, 4]);
  });
  test('refusals are distinct from link loss', () async {
    refuse = true;
    await expectLater(link.status(), throwsA(isA<PumpRefused>()));
    refuse = false;
    expect((await link.status()).deviceId, 'board');
    link.close();
    expect(closed, true);
    await expectLater(link.status(), throwsA(isA<Exception>()));
    expect(packets.length, 2);
  });
}
