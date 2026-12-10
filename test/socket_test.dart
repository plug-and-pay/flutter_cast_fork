import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cast/cast_channel/cast_channel.pb.dart';
import 'package:cast/socket.dart';
import 'package:flutter_test/flutter_test.dart';

/// A cast frame as a device sends it: a 4-byte big-endian length, then the message.
Uint8List frame(String namespace, Map<String, dynamic> payload) {
  final message = CastMessage()
    ..protocolVersion = CastMessage_ProtocolVersion.CASTV2_1_0
    ..sourceId = 'receiver-0'
    ..destinationId = 'sender-0'
    ..namespace = namespace
    ..payloadType = CastMessage_PayloadType.STRING
    ..payloadUtf8 = jsonEncode(payload);

  return withHeader(message.writeToBuffer());
}

Uint8List withHeader(List<int> body) {
  final header = ByteData(4)..setUint32(0, body.length);

  return Uint8List.fromList(<int>[...header.buffer.asUint8List(), ...body]);
}

/// Runs [body] in a zone that collects every error nothing handled, the way the app's crash reporter sees them.
Future<List<Object>> unhandledErrorsOf(Future<void> Function() body) async {
  final unhandled = <Object>[];
  final done = Completer<void>();

  unawaited(
    runZonedGuarded(() async {
      await body();
      done.complete();
    }, (Object error, StackTrace stackTrace) {
      unhandled.add(error);
      if (!done.isCompleted) {
        done.completeError(error, stackTrace);
      }
    }),
  );

  await done.future.catchError((_) {});
  // Errors from the socket arrive a little after the last await.
  await Future<void>.delayed(const Duration(milliseconds: 200));

  return unhandled;
}

void main() {
  late ServerSocket server;
  late Future<Socket> deviceSide;

  setUp(() async {
    server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    deviceSide = server.first;
  });

  tearDown(() => server.close());

  Future<CastSocket> connect() async => CastSocket.fromSocket(await Socket.connect(server.address, server.port));

  group('reading', () {
    test('reads messages that arrive split over chunks or several in one chunk', () async {
      final castSocket = await connect();
      final device = await deviceSide;
      final received = <String>[];
      final allReceived = Completer<void>();
      castSocket.stream.listen((CastSocketMessage message) {
        received.add(message.payload['type'] as String);
        if (received.length == 3) {
          allReceived.complete();
        }
      });

      final first = frame('urn:x-cast:com.google.cast.media', <String, dynamic>{'type': 'ONE'});
      final second = frame('urn:x-cast:com.google.cast.media', <String, dynamic>{'type': 'TWO'});
      final third = frame('urn:x-cast:com.google.cast.media', <String, dynamic>{'type': 'THREE'});

      // Two whole messages and the first 3 bytes of the third in one chunk: less than its header.
      device.add(<int>[...first, ...second, ...third.sublist(0, 3)]);
      await device.flush();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      // The rest of the header and half the body.
      device.add(third.sublist(3, third.length ~/ 2));
      await device.flush();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      device.add(third.sublist(third.length ~/ 2));
      await device.flush();

      await allReceived.future.timeout(const Duration(seconds: 2));
      expect(received, <String>['ONE', 'TWO', 'THREE']);

      await castSocket.close();
      device.destroy();
    });

    test('skips a message that is no cast message and reads the next one', () async {
      final unhandled = await unhandledErrorsOf(() async {
        final castSocket = await connect();
        final device = await deviceSide;
        final received = Completer<CastSocketMessage>();
        castSocket.stream.listen(received.complete);

        device.add(<int>[
          ...withHeader(<int>[0xff, 0xff, 0xff, 0xff, 0xff]),
          ...frame('urn:x-cast:com.google.cast.media', <String, dynamic>{'type': 'AFTER'}),
        ]);
        await device.flush();

        final message = await received.future.timeout(const Duration(seconds: 2));
        expect(message.payload['type'], 'AFTER');

        await castSocket.close();
        device.destroy();
      });

      expect(unhandled, isEmpty);
    });

    test('skips a cast message whose payload is no JSON object', () async {
      final unhandled = await unhandledErrorsOf(() async {
        final castSocket = await connect();
        final device = await deviceSide;
        final received = Completer<CastSocketMessage>();
        castSocket.stream.listen(received.complete);

        final notJson = CastMessage()
          ..protocolVersion = CastMessage_ProtocolVersion.CASTV2_1_0
          ..sourceId = 'receiver-0'
          ..destinationId = 'sender-0'
          ..namespace = 'urn:x-cast:com.google.cast.media'
          ..payloadType = CastMessage_PayloadType.STRING
          ..payloadUtf8 = '[1, 2]';
        device.add(<int>[
          ...withHeader(notJson.writeToBuffer()),
          ...frame('urn:x-cast:com.google.cast.media', <String, dynamic>{'type': 'AFTER'}),
        ]);
        await device.flush();

        final message = await received.future.timeout(const Duration(seconds: 2));
        expect(message.payload['type'], 'AFTER');

        await castSocket.close();
        device.destroy();
      });

      expect(unhandled, isEmpty);
    });
  });

  group('a connection the device dropped', () {
    // What iOS does to the socket while the app is in the background: the next write fails with "Broken pipe" or
    // "Connection reset by peer" on the socket's `done`, which nothing listened to.
    test('reports the broken write on the stream, not as an unhandled error', () async {
      final streamErrors = <Object>[];
      var isStreamDone = false;
      late CastSocket castSocket;

      final unhandled = await unhandledErrorsOf(() async {
        castSocket = await connect();
        final device = await deviceSide;
        castSocket.stream.listen((_) {}, onError: streamErrors.add, onDone: () => isStreamDone = true);

        device.destroy();

        // Keep writing until the OS tells the socket the other side is gone.
        final stopwatch = Stopwatch()..start();
        while (!castSocket.isClosed && stopwatch.elapsed < const Duration(seconds: 5)) {
          castSocket.sendMessage('urn:x-cast:com.google.cast.media', 'sender-0', 'receiver-0', <String, dynamic>{
            'type': 'GET_STATUS',
            'padding': 'x' * 4096,
          });
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });

      expect(unhandled, isEmpty);
      expect(castSocket.isClosed, isTrue);
      expect(isStreamDone, isTrue);
      expect(streamErrors.length, lessThanOrEqualTo(1));
      expect(streamErrors.every((Object error) => error is SocketException), isTrue);
    });

    test('sends, flushes and closes without an error afterwards', () async {
      late CastSocket castSocket;

      final unhandled = await unhandledErrorsOf(() async {
        castSocket = await connect();
        final device = await deviceSide;
        castSocket.stream.listen((_) {}, onError: (_) {});

        device.destroy();
        final stopwatch = Stopwatch()..start();
        while (!castSocket.isClosed && stopwatch.elapsed < const Duration(seconds: 5)) {
          castSocket.sendMessage('urn:x-cast:com.google.cast.media', 'sender-0', 'receiver-0', <String, dynamic>{
            'padding': 'x' * 4096,
          });
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }

        castSocket.sendMessage('urn:x-cast:com.google.cast.media', 'sender-0', 'receiver-0', <String, dynamic>{});
        await castSocket.flush();
        await castSocket.close();
      });

      expect(unhandled, isEmpty);
    });
  });

  group('a connection the app closed', () {
    // The "StreamSink is closed" crash: a seek or pause sent after the session ended.
    test('ignores messages sent after close', () async {
      final unhandled = await unhandledErrorsOf(() async {
        final castSocket = await connect();
        final device = await deviceSide;

        await castSocket.close();
        expect(castSocket.isClosed, isTrue);

        castSocket.sendMessage('urn:x-cast:com.google.cast.media', 'sender-0', 'receiver-0', <String, dynamic>{});
        await castSocket.flush();
        await castSocket.close();
        device.destroy();
      });

      expect(unhandled, isEmpty);
    });

    test('still writes while the connection is open', () async {
      final castSocket = await connect();
      final device = await deviceSide;
      final bytes = <int>[];
      final gotFrame = Completer<void>();
      device.listen((Uint8List chunk) {
        bytes.addAll(chunk);
        if (bytes.length >= 4 &&
            bytes.length >= 4 + ByteData.sublistView(Uint8List.fromList(bytes), 0, 4).getUint32(0)) {
          if (!gotFrame.isCompleted) {
            gotFrame.complete();
          }
        }
      });

      castSocket.sendMessage('urn:x-cast:com.google.cast.media', 'sender-0', 'receiver-0', <String, dynamic>{
        'type': 'PLAY',
      });
      await castSocket.flush();
      await gotFrame.future.timeout(const Duration(seconds: 2));

      final body = Uint8List.fromList(bytes.sublist(4));
      final message = CastMessage.fromBuffer(body);
      expect(message.namespace, 'urn:x-cast:com.google.cast.media');
      expect(jsonDecode(message.payloadUtf8), <String, dynamic>{'type': 'PLAY', 'requestId': 0});

      await castSocket.close();
      device.destroy();
    });
  });
}
