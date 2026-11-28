// Experimental: send a ring push-to-talk clip to Google Gemini and get a
// spoken reply. Opt-in only — audio leaves the phone ONLY when the user turns
// this on and supplies their own Gemini API key (Google AI Studio).
//
// One request per clip: the 16 kHz mono WAV goes up as inline audio; Gemini
// returns JSON {heard, reply}. The last few exchanges are sent back as text so
// follow-up questions keep context.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

class GeminiExchange {
  GeminiExchange(this.at, this.heard, this.reply);
  final DateTime at;
  final String heard;
  final String reply;
}

class SR116Gemini {
  SR116Gemini._();
  static final SR116Gemini instance = SR116Gemini._();

  static const _tts = MethodChannel('ringularity/tts');
  static const _systemPrompt =
      'You are a concise voice assistant. The user speaks to you through a '
      'smart ring microphone; your reply will be read aloud by the phone, so '
      'answer in one to three short spoken sentences, no markdown, no lists. '
      'If the audio is empty or unintelligible, say you did not catch that.';

  final List<GeminiExchange> history = [];

  Future<void> speak(String text) async {
    try {
      await _tts.invokeMethod('speak', {'text': text});
    } catch (_) {}
  }

  Future<void> stopSpeaking() async {
    try {
      await _tts.invokeMethod('stop');
    } catch (_) {}
  }

  /// Send [wav] (16 kHz mono PCM WAV) to Gemini. Returns the exchange.
  Future<GeminiExchange> ask(
    Uint8List wav, {
    required String apiKey,
    required String model,
    DateTime? recordedAt,
  }) async {
    final contents = <Map<String, dynamic>>[];
    // Recent context as plain text turns (audio isn't re-sent).
    for (final h in history.length > 6 ? history.sublist(history.length - 6) : history) {
      contents.add({
        'role': 'user',
        'parts': [
          {'text': h.heard}
        ]
      });
      contents.add({
        'role': 'model',
        'parts': [
          {'text': jsonEncode({'heard': h.heard, 'reply': h.reply})}
        ]
      });
    }
    final when = recordedAt == null
        ? ''
        : ' (recorded at ${recordedAt.toLocal().toIso8601String()})';
    contents.add({
      'role': 'user',
      'parts': [
        {
          'inline_data': {'mime_type': 'audio/wav', 'data': base64Encode(wav)}
        },
        {'text': 'Voice message from the ring$when. Respond to it.'}
      ]
    });

    final body = {
      'system_instruction': {
        'parts': [
          {'text': _systemPrompt}
        ]
      },
      'contents': contents,
      'generationConfig': {
        'responseMimeType': 'application/json',
        'responseSchema': {
          'type': 'OBJECT',
          'properties': {
            'heard': {'type': 'STRING', 'description': 'What the user said'},
            'reply': {'type': 'STRING', 'description': 'Spoken reply'},
          },
          'required': ['heard', 'reply'],
        },
      },
    };

    final uri = Uri.parse('https://generativelanguage.googleapis.com/v1beta/'
        'models/${Uri.encodeComponent(model)}:generateContent');
    // Retry transient network failures (connection aborted mid-write when the
    // phone switches networks / wakes from doze). HTTP errors are not retried.
    final payload = jsonEncode(body);
    http.Response? resp;
    for (var attempt = 1;; attempt++) {
      final client = http.Client();
      try {
        resp = await client
            .post(uri,
                headers: {
                  'Content-Type': 'application/json',
                  'x-goog-api-key': apiKey,
                },
                body: payload)
            .timeout(const Duration(seconds: 45));
        break;
      } on http.ClientException {
        if (attempt >= 3) rethrow;
      } on TimeoutException {
        if (attempt >= 3) rethrow;
      } finally {
        client.close();
      }
      await Future.delayed(Duration(milliseconds: 800 * attempt));
    }
    if (resp.statusCode != 200) {
      String msg = resp.body;
      try {
        msg = (jsonDecode(resp.body)['error']?['message'] as String?) ?? msg;
      } catch (_) {}
      throw Exception('Gemini HTTP ${resp.statusCode}: '
          '${msg.length > 200 ? msg.substring(0, 200) : msg}');
    }
    final j = jsonDecode(resp.body) as Map<String, dynamic>;
    final parts = (j['candidates'] as List?)?.first?['content']?['parts'] as List?;
    final text = parts
            ?.map((p) => (p as Map)['text'] as String? ?? '')
            .join() ??
        '';
    String heard = '', reply = text;
    try {
      final o = jsonDecode(text) as Map<String, dynamic>;
      heard = (o['heard'] as String?)?.trim() ?? '';
      reply = (o['reply'] as String?)?.trim() ?? text;
    } catch (_) {}
    if (reply.isEmpty) reply = "Sorry, I didn't get a response.";
    final ex = GeminiExchange(DateTime.now(), heard, reply);
    history.add(ex);
    if (history.length > 20) history.removeRange(0, history.length - 20);
    return ex;
  }
}
