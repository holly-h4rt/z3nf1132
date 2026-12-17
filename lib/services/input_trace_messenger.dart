// ignore_for_file: deprecated_member_use

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'webdav_debug_log.dart';
import 'startup_gate.dart';

class Z3nF113Binding extends WidgetsFlutterBinding {
  static WidgetsBinding ensureInitialized() => Z3nF113Binding();

  @override
  BinaryMessenger createBinaryMessenger() {
    return InputTraceMessenger(super.createBinaryMessenger());
  }
}

class InputTraceMessenger extends BinaryMessenger {
  InputTraceMessenger(this.delegate);

  final BinaryMessenger delegate;
  static const JSONMethodCodec _codec = JSONMethodCodec();
  static int _textInputSequence = 0;

  void verifyInstalled() {
    WebdavDebugLog.logAlways(
      '[input] BinaryMessenger=$runtimeType '
      'delegate=${delegate.runtimeType} channels=navigation,textInput codec=JSON',
    );
  }

  @override
  Future<ByteData?>? send(String channel, ByteData? message) {
    _trace(channel, message, incoming: false);
    return delegate.send(channel, message);
  }

  @override
  void setMessageHandler(String channel, MessageHandler? handler) {
    if (handler == null) {
      delegate.setMessageHandler(channel, null);
      return;
    }
    delegate.setMessageHandler(channel, (ByteData? message) {
      _trace(channel, message, incoming: true);
      return handler(message);
    });
  }

  @override
  Future<void> handlePlatformMessage(
    String channel,
    ByteData? data,
    PlatformMessageResponseCallback? callback,
  ) {
    _trace(channel, data, incoming: true);
    return delegate.handlePlatformMessage(channel, data, callback);
  }

  static void _trace(String channel, ByteData? data, {required bool incoming}) {
    try {
      if (channel == SystemChannels.textInput.name) {
        _traceTextInput(data, incoming: incoming);
      } else if (channel == SystemChannels.navigation.name) {
        final call = _decode(data);
        if (call != null) {
          WebdavDebugLog.logAlways(
            '[input] Navigation channel ${incoming ? 'received' : 'sent'} ${call.method}',
          );
          if (!incoming && call.method == 'SystemNavigator.pop') {
            WebdavDebugLog.logAlways(
              '[input] SystemNavigator.pop Call source \n${StackTrace.current}',
            );
          }
        }
      }
    } catch (_) {
      // Diagnostics must not affect platform messages.
    }
  }

  static MethodCall? _decode(ByteData? data) {
    if (data == null) return null;
    try {
      // The platform message body is the encoding of encodeMethodCall() ([method name, parameters]) and must be used
      // decodeMethodCall decoding; decodeEnvelope is the "return value of the method call"
      // ([success, result]) used. Using the wrong API will cause each TextInput request to
      // It is swallowed silently, resulting in the [input] text sequence being unable to write a single line (actual test on 2026-11-29).
      // Both textInput / navigation channels use JSONMethodCodec (see system_channels.dart).
      return _codec.decodeMethodCall(data);
    } catch (_) {
      return null;
    }
  }

  static void _traceTextInput(ByteData? data, {required bool incoming}) {
    final call = _decode(data);
    if (call == null) return;
    if (incoming) StartupGate.instance.noteInput();
    final direction = incoming ? 'received' : 'issue';
    final sequence = ++_textInputSequence;
    switch (call.method) {
      case 'TextInput.setClient':
        final args = call.arguments;
        if (args is List && args.isNotEmpty) {
          WebdavDebugLog.logAlways(
            '[input] text $direction ${call.method} sequence=#$sequence'
            'client=${args.first}',
          );
        }
      // ⚠️ The method name must be `TextInputClient.updateEditingState` (not
      // `TextInput.updateEditingState`) - see flutter text_input.dart
      // `_handleTextInputCall` switch. Writing the latter will cause each keystroke to fall into default
      // Branch, only the method name, the number of characters and the selection are not visible in the log (actual measurement on 2026-11-29).
      case 'TextInputClient.updateEditingState':
      case 'TextInputClient.updateEditingStateWithDeltas':
      case 'TextInput.updateEditingState':
      case 'TextInput.setEditingState':
        final args = call.arguments;
        if (args is List && args.length >= 2) {
          WebdavDebugLog.logAlways(
            '[input] text $direction ${call.method} sequence=#$sequence'
            'client=${args[0]} ${_describeEditingValue(args[1])}',
          );
        } else {
          WebdavDebugLog.logAlways(
            '[input] text $direction ${call.method} sequence=#$sequence'
            'Parameter exception=${args.runtimeType}',
          );
        }
      case 'TextInputClient.performAction':
      case 'TextInput.performAction':
        final args = call.arguments;
        if (args is List && args.length >= 2) {
          WebdavDebugLog.logAlways(
            '[input] text $direction ${call.method} sequence=#$sequence'
            'client=${args[0]} action=${args[1]}',
          );
        }
      default:
        WebdavDebugLog.logAlways(
          '[input] text $direction ${call.method} sequence=#$sequence',
        );
    }
  }

  static String _describeEditingValue(Object? value) {
    if (value is! Map) return 'status=unknown';
    final text = value['text'];
    final selection = value['selection'];
    final composing = value['composing'];
    return 'Character=${text is String ? text.runes.length : '?'}'
        'Selection=${_describeRange(selection)} Combination=${_describeRange(composing)}';
  }

  static String _describeRange(Object? value) {
    if (value is! Map) return '-';
    final base = value['base'];
    final extent = value['extent'];
    return '${base is int ? base : '?'}..${extent is int ? extent : '?'}';
  }
}
