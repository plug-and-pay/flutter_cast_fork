import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'cast_channel/cast_channel.pb.dart';

class CastSocketMessage {
  final String namespace;
  final Map<String, dynamic> payload;

  const CastSocketMessage(this.namespace, this.payload);
}

class CastSocket {
  Stream<CastSocketMessage> get stream => _controller.stream;

  /// The TLS socket to the device; any [Socket] in tests.
  final Socket _socket;
  int _requestId = 0;

  static const _headerLength = 4;

  /// Received bytes that don't form a whole message yet.
  final _received = BytesBuilder(copy: false);

  final _controller = StreamController<CastSocketMessage>.broadcast();

  /// Set once the connection is gone: closed by either side, or broken. Nothing is written after that.
  bool _isClosed = false;

  /// Whether [stream] already carries the error the connection broke on, so [Socket.done] doesn't add it twice.
  bool _hasReportedError = false;

  CastSocket._(this._socket);

  /// A socket over an already connected [socket], for tests.
  @visibleForTesting
  factory CastSocket.fromSocket(Socket socket) {
    final castSocket = CastSocket._(socket);
    castSocket._startListening();

    return castSocket;
  }

  /// Whether the connection is gone.
  bool get isClosed => _isClosed;

  static Future<CastSocket> connect(String host, int port, [Duration? timeout]) async {
    timeout ??= Duration(seconds: 10);

    final _socket = await SecureSocket.connect(
      host,
      port,
      onBadCertificate: (X509Certificate certificate) => true, // chromecast use self-signed certificate
      timeout: timeout,
    );

    final socket = CastSocket._(_socket);
    socket._startListening();

    return socket;
  }

  void _startListening() {
    _socket.listen((event) {
      // happen
      if (_controller.isClosed) {
        return;
      }

      _received.add(event);
      _readMessages();
    }, onError: (Object error, StackTrace stackTrace) {
      _isClosed = true;
      _addError(error, stackTrace);
    }, onDone: () {
      _isClosed = true;
      _controller.close();
    }, cancelOnError: false);

    // A write to a connection the device or the OS already dropped (the app was in the background, the device went
    // off the network) fails on `done`, not on the stream. Without a handler that error crashes the app.
    _socket.done.then<void>((_) => _isClosed = true, onError: (Object error, StackTrace stackTrace) {
      _isClosed = true;
      _addError(error, stackTrace);
    });
  }

  /// Every message is a 4-byte big-endian length followed by that many bytes. TCP hands them over in chunks that can
  /// end halfway a message or hold several, so the bytes are collected until a whole message is in.
  void _readMessages() {
    var bytes = _received.takeBytes();
    var offset = 0;

    while (bytes.length - offset >= _headerLength) {
      final length = ByteData.sublistView(bytes, offset, offset + _headerLength).getUint32(0);
      if (bytes.length - offset - _headerLength < length) {
        break;
      }

      final start = offset + _headerLength;
      offset = start + length;
      _readMessage(Uint8List.sublistView(bytes, start, offset));
    }

    _received.add(Uint8List.sublistView(bytes, offset));
  }

  /// A message that is no cast message or carries no JSON is skipped: the ones after it are still read.
  void _readMessage(Uint8List bytes) {
    final CastMessage message;
    final Map<String, dynamic> payload;

    try {
      message = CastMessage.fromBuffer(bytes);
      payload = jsonDecode(message.payloadUtf8) as Map<String, dynamic>;
    } catch (_) {
      return;
    }

    if (!_controller.isClosed) {
      _controller.add(CastSocketMessage(message.namespace, payload));
    }
  }

  void _addError(Object error, StackTrace stackTrace) {
    if (_hasReportedError || _controller.isClosed) {
      return;
    }

    _hasReportedError = true;
    _controller.addError(error, stackTrace);
  }

  /// Closes the connection. A connection that is already broken closes without an error.
  Future<dynamic> close() async {
    _isClosed = true;

    try {
      return await _socket.close();
    } on IOException catch (_) {
      return null;
    }
  }

  /// Sends [payload]. Does nothing once the connection is gone: the device can't receive it anymore, and [stream]
  /// already reported why.
  void sendMessage(String namespace, String sourceId, String destinationId, Map<String, dynamic> payload) {
    if (_isClosed) {
      return;
    }

    if (payload['requestId'] == null) {
      payload['requestId'] = _requestId;
      _requestId += 1;
    }

    CastMessage castMessage = CastMessage();
    castMessage.protocolVersion = CastMessage_ProtocolVersion.CASTV2_1_0;
    castMessage.sourceId = sourceId;
    castMessage.destinationId = destinationId;
    castMessage.namespace = namespace;
    castMessage.payloadType = CastMessage_PayloadType.STRING;
    castMessage.payloadUtf8 = jsonEncode(payload);

    Uint8List bytes = castMessage.writeToBuffer();
    Uint32List headers = Uint32List.fromList(_writeUInt32BE(List<int>.filled(4, 0), bytes.lengthInBytes));
    Uint32List data = Uint32List.fromList(headers.toList()..addAll(bytes.toList()));

    try {
      _socket.add(data);
    } on StateError catch (_) {
      // The socket was closed between the check above and this write.
      _isClosed = true;
    }
  }

  /// Waits until everything sent has been written. Does nothing once the connection is gone.
  Future<dynamic> flush() async {
    if (_isClosed) {
      return null;
    }

    try {
      return await _socket.flush();
    } on IOException catch (_) {
      _isClosed = true;
      return null;
    } on StateError catch (_) {
      _isClosed = true;
      return null;
    }
  }

  static final Function _writeUInt32BE = (target, value) {
    target[0] = ((value & 0xffffffff) >> 24);
    target[1] = ((value & 0xffffffff) >> 16);
    target[2] = ((value & 0xffffffff) >> 8);
    target[3] = ((value & 0xffffffff) & 0xff);
    return target;
  };
}
