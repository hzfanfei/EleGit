import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../chat/chat_image.dart';
import '../copy/ask_engine.dart';
import '../copy/errors.dart';
import '../models.dart';
import '../device_transport.dart';
import '../transport_identity.dart';
import '../models/diagnostics.dart';
import '../utils/async_gate.dart';
import '../voice/background_work.dart';
import 'link_quality.dart';
import 'link_route.dart';
import 'sse_stream.dart';

bool chatEventHasVisibleText(ChatStreamEvent event) {
  if (event.pcm != null && event.pcm!.isNotEmpty) return true;
  if (event.text.isEmpty) return false;
  return event.type == 'delta' ||
      event.type == 'done' ||
      event.type == 'caption';
}

Duration chatStreamRetryDelay(int failures) {
  switch (failures) {
    case 1:
      return const Duration(seconds: 2);
    case 2:
      return const Duration(seconds: 4);
    default:
      return const Duration(seconds: 6);
  }
}

/// The server already accepted the turn, then the body dropped.
/// Retrying would abort the answer that is still being written.
class AcceptedChatDrop implements Exception {
  AcceptedChatDrop(this.cause);
  final Object cause;

  @override
  String toString() => cause.toString();
}

bool shouldRetryChatStreamBeforeText({
  required bool sawText,
  required int failures,
  required bool cancelled,
  required Object error,
  bool sawEvent = false,
}) {
  if (cancelled || error is OperationCancelled || error is AcceptedChatDrop) {
    return false;
  }
  if (error is ApiException) return false;
  // A second POST aborts the turn already running on the server.
  if (sawText || sawEvent) return false;
  return failures < 4;
}

class ApiException implements Exception {
  ApiException(this.message);
  final String message;

  @override
  String toString() => message;
}

class OperationCancelled implements Exception {
  const OperationCancelled();

  @override
  String toString() => 'cancelled';
}

class MermaidRender {
  const MermaidRender({this.png, this.svg});

  final Uint8List? png;
  final String? svg;
}

class _ChatRequest {
  _ChatRequest(this.turnId);
  final String? turnId;
  http.Client? client;
  bool cancelled = false;
}

class WenxiangApi {
  bool get ephemeral => false;
  Future<void> prepareVoiceChatSession({String? sessionId, bool agentMode = false}) async {}
  WenxiangApi({required String baseUrl, required this.apiKey})
      : baseUrl = normalizeBaseUrl(baseUrl),
        _tunnelUrl = normalizeBaseUrl(baseUrl);

  String baseUrl;
  final String _tunnelUrl;
  String get publicUrl => _tunnelUrl;
  final String apiKey;
  final ValueNotifier<int> linkEpoch = ValueNotifier(0);
  Future<void>? _preferring;

  String get linkLabel => linkRouteLabel(baseUrl);

  void _useBase(String url) {
    final next = normalizeBaseUrl(url);
    if (next.isEmpty || next == baseUrl) {
      linkEpoch.value++;
      return;
    }
    baseUrl = next;
    linkEpoch.value++;
  }

  /// Probe [lanUrls] and switch to the first one that answers. Otherwise stay
  /// on the current address, or fall back to the baked tunnel URL if LAN died.
  Future<void> preferLan(List<String> lanUrls) {
    final running = _preferring;
    if (running != null) return running;
    final task = _preferLan(lanUrls);
    _preferring = task;
    return task.whenComplete(() {
      if (identical(_preferring, task)) _preferring = null;
    });
  }

  Future<void> _preferLan(List<String> lanUrls) async {
    if (isLanBaseUrl(baseUrl)) {
      if (await _healthOk(baseUrl, const Duration(milliseconds: 700))) {
        linkEpoch.value++;
        return;
      }
    }
    final candidates = <String>[];
    final seen = <String>{};
    for (final raw in lanUrls) {
      final url = normalizeBaseUrl(raw);
      if (url.isEmpty || !isLanBaseUrl(url) || url == baseUrl) continue;
      if (Uri.parse(_tunnelUrl).host == protectedHost) {
        DeviceTransport.protectLan(Uri.parse(url));
      }
      if (seen.add(url)) candidates.add(url);
    }
    if (candidates.isNotEmpty) {
      final winner = await _firstHealthy(candidates);
      if (winner != null) {
        _useBase(winner);
        return;
      }
    }
    if (isLanBaseUrl(baseUrl) && baseUrl != _tunnelUrl) {
      _useBase(_tunnelUrl);
      return;
    }
    linkEpoch.value++;
  }

  Future<String?> _firstHealthy(List<String> urls) {
    final done = Completer<String?>();
    var pending = urls.length;
    for (final url in urls) {
      unawaited(_healthOk(url, const Duration(milliseconds: 700)).then((ok) {
        if (ok && !done.isCompleted) done.complete(url);
      }).whenComplete(() {
        pending -= 1;
        if (pending == 0 && !done.isCompleted) done.complete(null);
      }));
    }
    return done.future;
  }

  Future<bool> _healthOk(String root, Duration timeout) async {
    final probe = await probeHealthAt(root, timeout: timeout, apiKey: apiKey);
    return probe.ok;
  }

  /// Round-trip to `/health` on the current [baseUrl]. Used for the header ping UI.
  Future<HealthProbeResult> probeHealth({
    Duration timeout = const Duration(seconds: 5),
  }) {
    return probeHealthAt(baseUrl, timeout: timeout, apiKey: apiKey);
  }

  Uri _uri(String path, [Map<String, String>? query]) {
    final root = baseUrl.replaceAll(RegExp(r'/$'), '');
    return Uri.parse('$root$path').replace(queryParameters: query);
  }

  Map<String, String> get headers => {
        'Content-Type': 'application/json',
        'X-Wenxiang-Key': apiKey,
        'ngrok-skip-browser-warning': 'true',
      };

  Uri voiceUri() {
    return _voiceWsUri('/v1/voice');
  }

  Uri sttUri() {
    return _voiceWsUri('/v1/voice/stt');
  }

  Uri _voiceWsUri(String path) {
    final root = baseUrl.replaceAll(RegExp(r'/$'), '');
    final ws = root.startsWith('https')
        ? root.replaceFirst(RegExp(r'^https'), 'wss')
        : root.replaceFirst(RegExp(r'^http'), 'ws');
    return Uri.parse('$ws$path').replace(queryParameters: {
      'key': apiKey,
      'ngrok-skip-browser-warning': 'true',
    });
  }

  Map<String, String> get _headers => headers;

  /// Headers for authenticated GETs (e.g. book markdown images).
  Map<String, String> get assetHeaders => {
        'X-Wenxiang-Key': apiKey,
        'ngrok-skip-browser-warning': 'true',
      };

  Uri bookAssetUri(String bookId, String cacheRelativePath) {
    return _uri('/v1/books/$bookId/asset', {'path': cacheRelativePath});
  }

  Future<Uint8List> fetchBookAssetBytes(
      String bookId, String cacheRelativePath) {
    return bookAssetGate.run(() {
      return retryTransient(
          () => _getAssetBytes(bookAssetUri(bookId, cacheRelativePath)));
    });
  }

  Future<Uint8List> fetchBookAssetBytesFromCandidates(
    String bookId,
    Iterable<String> cacheRelativePaths,
  ) {
    return bookAssetGate.run(() {
      return retryTransient(() async {
        Object? last;
        for (final path in cacheRelativePaths) {
          final trimmed = path.trim();
          if (trimmed.isEmpty) continue;
          try {
            return await _getAssetBytes(bookAssetUri(bookId, trimmed));
          } catch (err) {
            last = err;
          }
        }
        throw last ?? ApiException('图片加载失败');
      });
    });
  }

  Future<Uint8List> fetchUrlBytes(Uri uri) {
    return bookAssetGate.run(() {
      return retryTransient(() => _getAssetBytes(uri));
    });
  }

  Future<Uint8List> _getAssetBytes(Uri uri) async {
    final res = await http
        .get(uri, headers: assetHeaders)
        .timeout(const Duration(seconds: 20));
    final type = res.headers['content-type'] ?? '';
    if (res.statusCode >= 400 ||
        res.bodyBytes.isEmpty ||
        type.contains('text/html')) {
      final html = type.contains('text/html') ? ' html interstitial' : '';
      throw ApiException('图片加载失败 HTTP ${res.statusCode}$html');
    }
    return res.bodyBytes;
  }

  /// Renders Mermaid on the companion. Prefer [MermaidRender.png]; [MermaidRender.svg]
  /// is the flutter_svg fallback for builds that only read `svg`.
  Future<MermaidRender> renderMermaidSvg(
    String code, {
    String theme = 'default',
    String backgroundColor = 'transparent',
  }) async {
    final trimmed = code.trim();
    if (trimmed.isEmpty) {
      throw ApiException('Mermaid 源码为空');
    }
    final res = await http
        .post(
          _uri('/v1/mermaid/render'),
          headers: headers,
          body: jsonEncode({
            'code': trimmed,
            'theme': theme,
            'backgroundColor': backgroundColor,
          }),
        )
        .timeout(const Duration(seconds: 40));
    if (res.statusCode >= 400) {
      String message = 'Mermaid 渲染失败 HTTP ${res.statusCode}';
      try {
        final body = jsonDecode(res.body) as Map<String, dynamic>;
        final err = body['error']?.toString();
        if (err != null && err.isNotEmpty) message = err;
      } catch (_) {}
      throw ApiException(message);
    }
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    Uint8List? png;
    final pngRaw = body['png']?.toString() ?? '';
    if (pngRaw.isNotEmpty) {
      try {
        final bytes = base64Decode(pngRaw);
        if (bytes.length >= 8) png = bytes;
      } catch (_) {}
    }
    final svg = body['svg']?.toString() ?? '';
    if (png == null && svg.trim().isEmpty) {
      throw ApiException('Mermaid 返回空图');
    }
    return MermaidRender(png: png, svg: svg.trim().isEmpty ? null : svg);
  }

  http.Client? _checkoutClient;
  final Map<String, _ChatRequest> _chatRequests = {};
  final _chatImageRequests = <String, Future<Uint8List>>{};
  http.Client? _bookVoiceClient;
  http.Client? _repoVoiceClient;
  http.Client? _speakClient;
  bool _checkoutCancelled = false;
  bool _bookVoiceCancelled = false;
  bool _repoVoiceCancelled = false;
  bool _speakCancelled = false;

  void cancelCheckout() {
    _checkoutCancelled = true;
    _checkoutClient?.close();
    _checkoutClient = null;
  }

  void cancelChat({String? sessionId, String? turnId}) {
    final id = sessionId?.trim() ?? '';
    final requests = id.isEmpty ? _chatRequests.values.toSet() : [_chatRequests[id]].nonNulls;
    for (final request in requests) {
      if (turnId != null && request.turnId != turnId) continue;
      request.cancelled = true;
      request.client?.close();
    }
    final targetTurn = turnId ?? _chatRequests[id]?.turnId;
    if (id.isNotEmpty) unawaited(_postChatCancel(id, targetTurn));
  }

  Future<void> replyInteraction({
    required String sessionId,
    required String requestId,
    required String kind,
    bool accept = false,
    bool skip = false,
    List<Map<String, dynamic>> answers = const [],
  }) async {
    final res = await http
        .post(
          _uri('/v1/chat/interact'),
          headers: _headers,
          body: jsonEncode({
            'sessionId': sessionId,
            'requestId': requestId,
            'kind': kind,
            'accept': accept,
            'skip': skip,
            'answers': answers,
          }),
        )
        .timeout(const Duration(seconds: 20));
    _json(res, fallback: '提交选择失败');
  }

  Future<void> steerChat({
    required String sessionId,
    required String turnId,
    required String message,
    List<ChatImageAttachment> images = const [],
  }) async {
    final res = await http
        .post(
          _uri('/v1/chat/steer'),
          headers: _headers,
          body: jsonEncode({
            'sessionId': sessionId,
            'turnId': turnId,
            'message': message,
            'images': images.map((image) => image.toJson()).toList(),
          }),
        )
        .timeout(const Duration(seconds: 25));
    _json(res, fallback: '引导未确认，请查看当前回答');
  }

  Future<void> _postChatCancel(String sessionId, String? turnId) async {
    try {
      await http
          .post(
            _uri('/v1/chat/cancel'),
            headers: _headers,
            body: jsonEncode({'sessionId': sessionId, if (turnId != null) 'turnId': turnId}),
          )
          .timeout(const Duration(seconds: 8));
    } catch (_) {}
  }

  void cancelBookVoiceTurn() {
    _bookVoiceCancelled = true;
    _bookVoiceClient?.close();
    _bookVoiceClient = null;
  }

  void cancelRepoVoiceTurn() {
    _repoVoiceCancelled = true;
    _repoVoiceClient?.close();
    _repoVoiceClient = null;
  }

  void cancelSpeakSummary() {
    _speakCancelled = true;
    _speakClient?.close();
    _speakClient = null;
  }

  Stream<ChatStreamEvent> speakSummaryStream({
    required String text,
    String? ttsVoice,
  }) {
    _speakCancelled = false;
    return _speakSummaryOnce(text: text, ttsVoice: ttsVoice);
  }

  Stream<ChatStreamEvent> _speakSummaryOnce({
    required String text,
    String? ttsVoice,
  }) async* {
    final client = http.Client();
    _speakClient = client;
    try {
      final request = http.Request('POST', _uri('/v1/voice/speak-summary'))
        ..headers.addAll({
          ..._headers,
          'Accept': 'text/event-stream',
        })
        ..body = jsonEncode({
          'text': text,
          if (ttsVoice != null && ttsVoice.isNotEmpty) 'ttsVoice': ttsVoice,
        });
      final res =
          await client.send(request).timeout(const Duration(seconds: 25));
      if (res.statusCode >= 400) {
        final raw = await res.stream.bytesToString();
        String error = '没能朗读这段回答';
        try {
          final decoded = jsonDecode(raw);
          error = (decoded['hint'] ?? decoded['error'] ?? error).toString();
        } catch (_) {}
        throw ApiException(error);
      }
      yield* streamWenxiangSseEvents(
        byteStream: res.stream,
        client: client,
        throwIfCancelled: () {
          if (_speakCancelled) throw const OperationCancelled();
        },
      );
    } catch (err) {
      if (_speakCancelled || err is OperationCancelled) {
        throw const OperationCancelled();
      }
      if (err is SseHeartbeatStale) {
        throw ApiException('朗读中断了，请再试一次。');
      }
      rethrow;
    } finally {
      if (identical(_speakClient, client)) _speakClient = null;
      client.close();
    }
  }

  Future<Map<String, dynamic>> _json(
    http.Response res, {
    required String fallback,
  }) async {
    Map<String, dynamic> body = {};
    if (res.body.isNotEmpty) {
      try {
        final decoded = jsonDecode(res.body);
        if (decoded is Map<String, dynamic>) body = decoded;
      } catch (_) {
        if (res.statusCode >= 400) {
          throw ApiException('$fallback（HTTP ${res.statusCode}）');
        }
      }
    }
    if (res.statusCode >= 400) {
      throw ApiException((body['error'] ?? fallback).toString());
    }
    return body;
  }

  Future<List<Map<String, dynamic>>> fetchErrorLogs({int limit = 200}) async {
    final capped = limit.clamp(1, 500);
    final res = await http
        .get(_uri('/v1/error-logs', {'limit': '$capped'}), headers: _headers)
        .timeout(const Duration(seconds: 15));
    final body = await _json(res, fallback: '拉取错误日志失败');
    final entries = body['entries'];
    if (entries is! List) return const [];
    return [
      for (final raw in entries)
        if (raw is Map) Map<String, dynamic>.from(raw),
    ];
  }

  Future<void> clearErrorLogs() async {
    final res = await http
        .delete(_uri('/v1/error-logs'), headers: _headers)
        .timeout(const Duration(seconds: 15));
    await _json(res, fallback: '清空错误日志失败');
  }

  Future<List<String>> uploadClientLogs(
    List<Map<String, dynamic>> entries, {
    String app = 'wenxiang',
    String platform = '',
  }) async {
    if (entries.isEmpty) return const [];
    final res = await http
        .post(
          _uri('/v1/client-logs'),
          headers: _headers,
          body: jsonEncode({
            'app': app,
            'platform': platform,
            'entries': entries,
          }),
        )
        .timeout(const Duration(seconds: 12));
    final body = await _json(res, fallback: '上传错误日志失败');
    final accepted = body['accepted'];
    if (accepted is! List) return const [];
    return [for (final id in accepted) id.toString()];
  }

  Future<void> ping() async {
    final res = await http
        .get(_uri('/health'), headers: _headers)
        .timeout(const Duration(seconds: 8));
    if (res.statusCode != 200) {
      throw ApiException('无法连接问象服务（HTTP ${res.statusCode}）');
    }
    if (apiKey.trim().isEmpty) {
      throw ApiException(
        'App 未配置 API Key。请在仓库根目录运行 node scripts/sync-app-env.js 后重新编译 App。',
      );
    }
  }

  Future<void> setTtsVoice(String ttsVoice) async {
    final res = await http
        .put(
          _uri('/v1/voice/tts-voice'),
          headers: _headers,
          body: jsonEncode({'ttsVoice': ttsVoice}),
        )
        .timeout(const Duration(seconds: 12));
    if (res.statusCode >= 400) {
      await _json(res, fallback: '保存音色失败');
    }
  }

  /// Synthesizes a short preview phrase for [ttsVoice]; PCM at 24 kHz unless header says otherwise.
  Future<TtsVoicePreview> previewTtsVoice(String ttsVoice,
      {String? text}) async {
    final res = await http
        .post(
          _uri('/v1/voice/tts-preview'),
          headers: _headers,
          body: jsonEncode({
            'ttsVoice': ttsVoice,
            if (text != null && text.isNotEmpty) 'text': text,
          }),
        )
        .timeout(const Duration(seconds: 90));
    if (res.statusCode >= 400) {
      await _json(res, fallback: '音色试听失败');
    }
    final rateHeader = res.headers['x-sample-rate'];
    final sampleRate = int.tryParse(rateHeader ?? '') ?? 24000;
    return TtsVoicePreview(pcm: res.bodyBytes, sampleRate: sampleRate);
  }

  Future<DiagnosticsProbeResult> runDiagnosticsProbe({String? ttsVoice}) async {
    final res = await http
        .post(
          _uri('/v1/diagnostics/probe'),
          headers: _headers,
          body: jsonEncode({
            if (ttsVoice != null && ttsVoice.isNotEmpty) 'ttsVoice': ttsVoice,
          }),
        )
        .timeout(const Duration(minutes: 3));
    final body = await _json(res, fallback: '通路检测失败');
    return DiagnosticsProbeResult.fromJson(body);
  }

  Future<void> setVoiceStack(String stack) async {
    final res = await http
        .put(
          _uri('/v1/settings/voice-stack'),
          headers: _headers,
          body: jsonEncode({'stack': stack}),
        )
        .timeout(const Duration(seconds: 90));
    if (res.statusCode >= 400) {
      await _json(res, fallback: '保存语音引擎失败');
    }
  }

  Future<Map<String, dynamic>> measureModelSpeed(AskEngineScope scope) async {
    final res = await http
        .post(_uri('/v1/settings/model-speed'),
            headers: _headers,
            body: jsonEncode({'scope': askEngineScopeId(scope)}))
        .timeout(const Duration(minutes: 4));
    return await _json(res, fallback: 'Model speed test failed');
  }

  Future<Map<String, dynamic>> codexUsage() async {
    final res = await http
        .get(_uri('/v1/settings/codex-usage'), headers: _headers)
        .timeout(const Duration(seconds: 20));
    return await _json(res, fallback: '获取 Codex 用量失败');
  }

  Future<Map<String, dynamic>> codexModels() async {
    final res = await http
        .get(_uri('/v1/settings/codex-models'), headers: _headers)
        .timeout(const Duration(seconds: 40));
    return await _json(res, fallback: '刷新 Codex 模型失败');
  }

  Future<void> setCodexModel(String model,
      {required AskEngineScope scope,
      String? effort,
      bool? fast,
      bool select = true}) async {
    final res = await http
        .put(_uri('/v1/settings/codex-model'),
            headers: _headers,
            body: jsonEncode({
              'model': model,
              'select': select,
              'scope': askEngineScopeId(scope),
              if (effort != null) 'effort': effort,
              if (fast != null) 'fast': fast
            }))
        .timeout(const Duration(seconds: 45));
    await _json(res, fallback: '保存 Codex 模型失败');
  }

  Future<void> setCursorModel(String model) async {
    final res = await http
        .put(
          _uri('/v1/settings/cursor-model'),
          headers: _headers,
          body: jsonEncode({'model': model}),
        )
        .timeout(const Duration(seconds: 20));
    if (res.statusCode >= 400) {
      await _json(res, fallback: '保存 Cursor 模型失败');
    }
  }

  Future<void> setAskEngine(String engine,
      {required AskEngineScope scope}) async {
    final body =
        jsonEncode({'engine': engine, 'scope': askEngineScopeId(scope)});
    final current = normalizeBaseUrl(baseUrl);
    final tunnel = normalizeBaseUrl(_tunnelUrl);
    final onDeadLanRisk = current != tunnel && isLanBaseUrl(current);
    http.Response res;
    try {
      res = await _putSettings(
        current,
        '/v1/settings/ask-engine',
        body,
        timeout: onDeadLanRisk
            ? const Duration(seconds: 8)
            : const Duration(seconds: 20),
      );
    } catch (err) {
      if (!onDeadLanRisk || !_linkFailed(err)) rethrow;
      _useBase(tunnel);
      res = await _putSettings(tunnel, '/v1/settings/ask-engine', body);
    }
    if (res.statusCode >= 400) {
      await _json(res, fallback: '保存问答方式失败');
    }
  }

  Future<http.Response> _putSettings(
    String root,
    String path,
    String body, {
    Duration timeout = const Duration(seconds: 20),
  }) {
    final uri = Uri.parse('${normalizeBaseUrl(root)}$path');
    return http.put(uri, headers: _headers, body: body).timeout(timeout);
  }

  bool _linkFailed(Object error) {
    final lower = error.toString().toLowerCase();
    return lower.contains('timeout') ||
        lower.contains('timed out') ||
        lower.contains('socketexception') ||
        lower.contains('connection refused') ||
        lower.contains('connection reset') ||
        lower.contains('failed host lookup') ||
        lower.contains('network is unreachable') ||
        lower.contains('no route to host') ||
        lower.contains('clientexception');
  }

  Future<ServerStatus> status() async {
    final res = await http
        .get(_uri('/v1/status'), headers: _headers)
        .timeout(const Duration(seconds: 12));
    final body = await _json(res, fallback: '读取状态失败');
    return ServerStatus.fromJson(body);
  }

  Future<OAuthStart> startOAuth() async {
    final res = await http
        .post(
          _uri('/v1/github/oauth/start'),
          headers: _headers,
          body: jsonEncode({'publicBaseUrl': baseUrl}),
        )
        .timeout(const Duration(seconds: 20));
    final body = await _json(res, fallback: '无法开始浏览器登录');
    return OAuthStart(
      state: (body['state'] ?? '').toString(),
      authorizeUrl: (body['authorizeUrl'] ?? '').toString(),
      redirectUri: (body['redirectUri'] ?? '').toString(),
    );
  }

  Future<bool> pollOAuth(String state) async {
    final res = await http
        .get(_uri('/v1/github/oauth/status', {'state': state}),
            headers: _headers)
        .timeout(const Duration(seconds: 15));
    final body = await _json(res, fallback: '登录尚未完成');
    if ((body['status'] ?? '') == 'error') {
      throw ApiException((body['error'] ?? 'GitHub 登录失败').toString());
    }
    return body['connected'] == true;
  }

  Future<CheckoutSyncStatus> checkoutStatus(
    String owner,
    String repo, {
    bool fetchRemote = true,
  }) async {
    final res = await http
        .get(
          _uri(
            '/v1/repos/$owner/$repo/checkout-status',
            fetchRemote ? null : const {'fetch': '0'},
          ),
          headers: _headers,
        )
        .timeout(const Duration(seconds: 45));
    final body = await _json(res, fallback: '读取本机仓库状态失败');
    return CheckoutSyncStatus.fromJson(body);
  }

  Future<CheckoutResult> checkout(String owner, String repo) async {
    final client = http.Client();
    _checkoutCancelled = false;
    _checkoutClient = client;
    await BackgroundWork.acquire();
    try {
      final res = await client
          .post(_uri('/v1/repos/$owner/$repo/checkout'), headers: _headers)
          .timeout(const Duration(minutes: 3));
      Map<String, dynamic> body = {};
      if (res.body.isNotEmpty) {
        try {
          final decoded = jsonDecode(res.body);
          if (decoded is Map<String, dynamic>) body = decoded;
        } catch (_) {}
      }
      if (res.statusCode == 499 || body['code'] == 'cancelled') {
        throw const OperationCancelled();
      }
      if (res.statusCode >= 400) {
        throw ApiException((body['error'] ?? '克隆仓库失败').toString());
      }
      final local = body['local'] as Map<String, dynamic>? ?? {};
      final present = local['present'] != false;
      final path = (body['path'] ?? local['path'] ?? '').toString();
      if (!present || path.isEmpty) {
        throw ApiException('仓库没有完整写到本机。请重试。');
      }
      return CheckoutResult(
        path: path,
        branch: (local['branch'] ?? '').toString(),
        head: (local['head'] ?? '').toString(),
      );
    } catch (err) {
      if (_checkoutCancelled || err is OperationCancelled) {
        throw const OperationCancelled();
      }
      rethrow;
    } finally {
      await BackgroundWork.release();
      if (identical(_checkoutClient, client)) _checkoutClient = null;
      client.close();
    }
  }

  Future<ServerStatus> savePat(String token) async {
    final res = await http
        .post(
          _uri('/v1/github/pat'),
          headers: _headers,
          body: jsonEncode({'token': token}),
        )
        .timeout(const Duration(seconds: 20));
    await _json(res, fallback: 'GitHub PAT 无效');
    return status();
  }

  Future<DeviceStart> startDevice() async {
    final res = await http
        .post(_uri('/v1/github/device/start'), headers: _headers)
        .timeout(const Duration(seconds: 20));
    final body = await _json(res, fallback: '无法开始设备码登录');
    return DeviceStart(
      deviceCode: (body['deviceCode'] ?? '').toString(),
      userCode: (body['userCode'] ?? '').toString(),
      verificationUri: (body['verificationUri'] ?? '').toString(),
      interval: (body['interval'] as num?)?.toInt() ?? 5,
    );
  }

  Future<bool> pollDevice(String deviceCode) async {
    final res = await http
        .get(
          _uri('/v1/github/device/poll', {'device_code': deviceCode}),
          headers: _headers,
        )
        .timeout(const Duration(seconds: 20));
    if (res.statusCode == 202) return false;
    await _json(res, fallback: '设备码尚未完成');
    return true;
  }

  Future<void> disconnectGithub() async {
    final res = await http
        .delete(_uri('/v1/github/session'), headers: _headers)
        .timeout(const Duration(seconds: 12));
    await _json(res, fallback: '断开失败');
  }

  Future<List<RepoItem>> repos(String query) async {
    final res = await http
        .get(_uri('/v1/repos', {'q': query}), headers: _headers)
        .timeout(const Duration(seconds: 25));
    final body = await _json(res, fallback: '拉取仓库失败');
    final list = (body['repos'] as List?) ?? [];
    return list
        .whereType<Map>()
        .map((e) => RepoItem.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  Future<RepoItem> createRepo({
    required String name,
    String description = '',
    bool privateRepo = true,
  }) async {
    final res = await http
        .post(
          _uri('/v1/repos'),
          headers: _headers,
          body: jsonEncode({
            'name': name,
            'description': description,
            'private': privateRepo,
          }),
        )
        .timeout(const Duration(seconds: 30));
    final body = await _json(res, fallback: '新建仓库失败');
    final repo = body['repo'];
    if (repo is! Map) throw ApiException('新建仓库失败');
    return RepoItem.fromJson(Map<String, dynamic>.from(repo));
  }

  Future<List<RepoItem>> localRepos(String query) async {
    final res = await http
        .get(_uri('/v1/repos/local', {'q': query}), headers: _headers)
        .timeout(const Duration(seconds: 15));
    final body = await _json(res, fallback: '读取本机仓库失败');
    final list = (body['repos'] as List?) ?? [];
    return list
        .whereType<Map>()
        .map((e) => RepoItem.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  Future<List<ChatSession>> listSessions(String owner, String repo) async {
    final res = await http
        .get(_uri('/v1/repos/$owner/$repo/sessions'), headers: _headers)
        .timeout(const Duration(seconds: 15));
    final body = await _json(res, fallback: '读取会话失败');
    final list = (body['sessions'] as List?) ?? [];
    return list
        .whereType<Map>()
        .map((e) => ChatSession.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  Future<ChatSession> createSession(String owner, String repo) async {
    final res = await http
        .post(_uri('/v1/repos/$owner/$repo/sessions'), headers: _headers)
        .timeout(const Duration(seconds: 15));
    final body = await _json(res, fallback: '新建会话失败');
    return ChatSession.fromJson(body);
  }

  Future<void> closeSession(String owner, String repo, String id) async {
    final res = await http
        .delete(_uri('/v1/repos/$owner/$repo/sessions/$id'), headers: _headers)
        .timeout(const Duration(seconds: 15));
    await _json(res, fallback: '关闭会话失败');
  }

  /// Pre-start Cursor ACP for this repo so the first chat token arrives sooner.
  Uri bookCoverUri(String bookId) => _uri('/v1/books/$bookId/cover');

  Future<StaticLibrary> listStaticFiles() async {
    final res = await http
        .get(_uri('/v1/static'), headers: _headers)
        .timeout(const Duration(seconds: 25));
    final body = await _json(res, fallback: '读取静态资源失败');
    final list = (body['files'] as List?) ?? [];
    return StaticLibrary(
      dir: (body['dir'] ?? '').toString(),
      files: list
          .whereType<Map>()
          .map((e) => StaticFileItem.fromJson(Map<String, dynamic>.from(e)))
          .toList(),
    );
  }

  Future<void> deleteStaticFile(String path) async {
    final res = await http
        .delete(_uri('/v1/static', {'path': path}), headers: _headers)
        .timeout(const Duration(seconds: 15));
    await _json(res, fallback: '删除资源失败');
  }

  Future<List<BookItem>> listBooks() async {
    final res = await http
        .get(_uri('/v1/books'), headers: _headers)
        .timeout(const Duration(seconds: 25));
    final body = await _json(res, fallback: '读取书单失败');
    final list = (body['books'] as List?) ?? [];
    return list
        .whereType<Map>()
        .map((e) => BookItem.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  Future<void> deleteBook(String bookId) async {
    final res = await http
        .delete(_uri('/v1/books/$bookId'), headers: _headers)
        .timeout(const Duration(seconds: 30));
    await _json(res, fallback: '删除书籍失败');
  }

  /// 服务端搜书（仅安娜的档案 HTML 源；App 找书默认走内置浏览器）。
  Future<List<BookSearchResult>> searchBooks(
    String query, {
    List<String>? sources,
    int? limit,
  }) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return [];
    final qp = <String, String>{
      'q': trimmed,
      'sources':
          (sources == null || sources.isEmpty) ? 'annas' : sources.join(','),
    };
    if (limit != null) qp['limit'] = limit.toString();
    final res = await http
        .get(_uri('/v1/books/search', qp), headers: _headers)
        .timeout(const Duration(seconds: 20));
    final body = await _json(res, fallback: '搜索失败');
    final list = (body['results'] as List?) ?? [];
    return list
        .whereType<Map>()
        .map((e) => BookSearchResult.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  /// Upload epub bytes captured on the phone (Anna anti-bot cookies stay on-device).
  Future<BookDownloadResult> importBookEpub(
    Uint8List bytes, {
    String? title,
    String? sourceUrl,
    String source = 'annas',
    void Function(BookDownloadProgress progress)? onProgress,
  }) async {
    onProgress?.call(
      BookDownloadProgress(
        phase: 'uploading',
        bytesReceived: 0,
        bytesTotal: bytes.length,
      ),
    );
    final headers = Map<String, String>.from(_headers);
    headers['Content-Type'] = 'application/octet-stream';
    if (title != null && title.isNotEmpty) headers['X-Book-Title'] = title;
    if (sourceUrl != null && sourceUrl.isNotEmpty) {
      headers['X-Book-Source-Url'] = sourceUrl;
    }
    headers['X-Book-Source'] = source;
    final res = await http
        .post(
          _uri('/v1/books/import'),
          headers: headers,
          body: bytes,
        )
        .timeout(const Duration(minutes: 25));
    onProgress?.call(
      BookDownloadProgress(
        phase: 'uploading',
        bytesReceived: bytes.length,
        bytesTotal: bytes.length,
      ),
    );
    final body = await _json(res, fallback: '上传电子书失败');
    return BookDownloadResult.fromJson(Map<String, dynamic>.from(body));
  }

  /// 把搜索结果里的 epub 下载到本机 books 目录。
  Future<BookDownloadResult> downloadBook({
    required String url,
    String? title,
    String? cookieHeader,
    String? referer,
    void Function(BookDownloadProgress progress)? onProgress,
  }) async {
    final res = await http
        .post(
          _uri('/v1/books/download'),
          headers: _headers,
          body: jsonEncode({
            'url': url,
            if (title != null && title.isNotEmpty) 'title': title,
            if (cookieHeader != null && cookieHeader.isNotEmpty)
              'cookieHeader': cookieHeader,
            if (referer != null && referer.isNotEmpty) 'referer': referer,
          }),
        )
        .timeout(const Duration(seconds: 30));
    final body = await _json(res, fallback: '下载失败');
    final jobId = (body['jobId'] ?? '').toString();
    if (jobId.isNotEmpty && body['status'] == 'pending') {
      return _pollBookDownloadJob(jobId, onProgress: onProgress);
    }
    return BookDownloadResult.fromJson(Map<String, dynamic>.from(body));
  }

  Future<BookDownloadResult> _pollBookDownloadJob(
    String jobId, {
    void Function(BookDownloadProgress progress)? onProgress,
  }) async {
    const pollEvery = Duration(milliseconds: 800);
    final deadline = DateTime.now().add(const Duration(minutes: 22));
    while (DateTime.now().isBefore(deadline)) {
      final res = await http
          .get(_uri('/v1/books/download/jobs/$jobId'), headers: _headers)
          .timeout(const Duration(seconds: 20));
      final body = await _json(res, fallback: '查询下载进度失败');
      final status = (body['status'] ?? '').toString();
      final progressRaw = body['progress'];
      if (progressRaw is Map && onProgress != null) {
        onProgress(
          BookDownloadProgress.fromJson(Map<String, dynamic>.from(progressRaw)),
        );
      }
      if (status == 'done') {
        return BookDownloadResult.fromJson(Map<String, dynamic>.from(body));
      }
      if (status == 'failed') {
        final msg = (body['error'] ?? '下载失败').toString();
        final debug = body['debug'];
        if (debug is Map) {
          recordBookDownloadDiag(
            msg,
            summary: _bookDownloadDebugSummary(debug),
          );
        }
        throw ApiException(msg);
      }
      await Future<void>.delayed(pollEvery);
    }
    throw ApiException('下载超时：文件较大或镜像较慢，请返回问书库查看是否已入库');
  }

  Future<List<ChatSession>> listBookSessions(String bookId) async {
    final res = await http
        .get(_uri('/v1/books/$bookId/sessions'), headers: _headers)
        .timeout(const Duration(seconds: 15));
    final body = await _json(res, fallback: '读取书籍会话失败');
    final list = (body['sessions'] as List?) ?? [];
    return list
        .whereType<Map>()
        .map((e) => ChatSession.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  Future<ChatSession> createBookSession(String bookId) async {
    final res = await http
        .post(_uri('/v1/books/$bookId/sessions'), headers: _headers)
        .timeout(const Duration(seconds: 15));
    final body = await _json(res, fallback: '新建书籍会话失败');
    return ChatSession.fromJson(body);
  }

  Future<void> closeBookSession(String bookId, String id) async {
    final res = await http
        .delete(_uri('/v1/books/$bookId/sessions/$id'), headers: _headers)
        .timeout(const Duration(seconds: 15));
    await _json(res, fallback: '关闭书籍会话失败');
  }

  Future<BookReadingManifest> fetchBookReadingManifest(String bookId) async {
    final res = await http
        .get(_uri('/v1/books/$bookId/reading'), headers: _headers)
        .timeout(const Duration(seconds: 60));
    final body = await _json(res, fallback: '加载书籍目录失败');
    return BookReadingManifest.fromJson(Map<String, dynamic>.from(body));
  }

  Future<String> fetchBookChapterMarkdown(
      String bookId, String filename) async {
    final safe = Uri.encodeComponent(filename);
    final res = await http
        .get(_uri('/v1/books/$bookId/chapters/$safe'), headers: _headers)
        .timeout(const Duration(seconds: 60));
    if (res.statusCode >= 400) {
      await _json(res, fallback: '加载章节失败');
    }
    return res.body;
  }

  Future<void> warmBookSession(String bookId, {String? sessionId}) async {
    final res = await http
        .post(
          _uri('/v1/books/$bookId/sessions/warm'),
          headers: _headers,
          body: jsonEncode({
            if (sessionId != null && sessionId.isNotEmpty)
              'sessionId': sessionId,
          }),
        )
        .timeout(const Duration(seconds: 45));
    if (res.statusCode >= 400) {
      await _json(res, fallback: '书籍预热失败');
    }
  }

  Stream<ChatStreamEvent> bookVoiceTurnStream({
    required String bookId,
    required String message,
    required List<ChatMessage> history,
    String? sessionId,
    String? chapter,
    String? ttsVoice,
  }) {
    _bookVoiceCancelled = false;
    return _retryBeforeVisible(
      () => _bookVoiceTurnOnce(
        bookId: bookId,
        message: message,
        history: history,
        sessionId: sessionId,
        chapter: chapter,
        ttsVoice: ttsVoice,
      ),
      cancelled: () => _bookVoiceCancelled,
    );
  }

  Stream<ChatStreamEvent> _bookVoiceTurnOnce({
    required String bookId,
    required String message,
    required List<ChatMessage> history,
    String? sessionId,
    String? chapter,
    String? ttsVoice,
  }) async* {
    final client = http.Client();
    _bookVoiceClient = client;
    try {
      final request = http.Request('POST', _uri('/v1/books/voice-turn'))
        ..headers.addAll({
          ..._headers,
          'Accept': 'text/event-stream',
        })
        ..body = jsonEncode({
          'bookId': bookId,
          'message': message,
          if (sessionId != null && sessionId.isNotEmpty) 'sessionId': sessionId,
          if (chapter != null && chapter.isNotEmpty) 'chapter': chapter,
          if (ttsVoice != null && ttsVoice.isNotEmpty) 'ttsVoice': ttsVoice,
          'history': history
              .map((m) => {'role': m.role, 'content': m.content})
              .toList(),
        });
      final res =
          await client.send(request).timeout(const Duration(seconds: 25));
      if (res.statusCode >= 400) {
        final raw = await res.stream.bytesToString();
        String error = '快问快答失败';
        try {
          error = (jsonDecode(raw)['error'] ?? error).toString();
        } catch (_) {}
        throw ApiException(error);
      }
      yield* streamQuickVoiceSseEvents(
        byteStream: res.stream,
        client: client,
        throwIfCancelled: () {
          if (_bookVoiceCancelled) throw const OperationCancelled();
        },
      );
    } catch (err) {
      if (_bookVoiceCancelled || err is OperationCancelled) {
        throw const OperationCancelled();
      }
      if (err is SseHeartbeatStale || err is VoiceReplyStalled) {
        throw AcceptedChatDrop(Exception(err.toString()));
      }
      rethrow;
    } finally {
      if (identical(_bookVoiceClient, client)) _bookVoiceClient = null;
      client.close();
    }
  }

  Stream<ChatStreamEvent> repoVoiceTurnStream({
    required String owner,
    required String repo,
    required String message,
    required List<ChatMessage> history,
    String? sessionId,
    String? ttsVoice,
    bool agentMode = false,
  }) {
    _repoVoiceCancelled = false;
    return _retryBeforeVisible(
      () => _repoVoiceTurnOnce(
        owner: owner,
        repo: repo,
        message: message,
        history: history,
        sessionId: sessionId,
        ttsVoice: ttsVoice,
        agentMode: agentMode,
      ),
      cancelled: () => _repoVoiceCancelled,
    );
  }

  Stream<ChatStreamEvent> _repoVoiceTurnOnce({
    required String owner,
    required String repo,
    required String message,
    required List<ChatMessage> history,
    String? sessionId,
    String? ttsVoice,
    bool agentMode = false,
  }) async* {
    final client = http.Client();
    _repoVoiceClient = client;
    try {
      final request = http.Request('POST', _uri('/v1/chat/voice-turn'))
        ..headers.addAll({
          ..._headers,
          'Accept': 'text/event-stream',
        })
        ..body = jsonEncode({
          'owner': owner,
          'repo': repo,
          'message': message,
          if (sessionId != null && sessionId.isNotEmpty) 'sessionId': sessionId,
          if (ttsVoice != null && ttsVoice.isNotEmpty) 'ttsVoice': ttsVoice,
          if (agentMode) 'agentMode': true,
          'history': history
              .map((m) => {'role': m.role, 'content': m.content})
              .toList(),
        });
      final res =
          await client.send(request).timeout(const Duration(seconds: 25));
      if (res.statusCode >= 400) {
        final raw = await res.stream.bytesToString();
        String error = '快问快答失败';
        try {
          error = (jsonDecode(raw)['error'] ?? error).toString();
        } catch (_) {}
        throw ApiException(error);
      }
      yield* streamQuickVoiceSseEvents(
        byteStream: res.stream,
        client: client,
        throwIfCancelled: () {
          if (_repoVoiceCancelled) throw const OperationCancelled();
        },
      );
    } catch (err) {
      if (_repoVoiceCancelled || err is OperationCancelled) {
        throw const OperationCancelled();
      }
      if (err is SseHeartbeatStale || err is VoiceReplyStalled) {
        throw AcceptedChatDrop(Exception(err.toString()));
      }
      rethrow;
    } finally {
      if (identical(_repoVoiceClient, client)) _repoVoiceClient = null;
      client.close();
    }
  }

  Stream<ChatStreamEvent> bookChatStream({
    required String bookId,
    required String message,
    required List<ChatMessage> history,
    String? sessionId,
    String? chapter,
    String? turnId,
  }) {
    final control = _ChatRequest(turnId);
    final key = sessionId?.trim().isNotEmpty == true ? sessionId!.trim() : _mintChatRequestId();
    _chatRequests[key] = control;
    return _trackedChatStream(control, key, () => _retryBeforeVisible(
      () => _bookChatStreamOnce(
        control: control,
        bookId: bookId,
        message: message,
        history: history,
        sessionId: sessionId,
        chapter: chapter,
        turnId: turnId,
      ),
      cancelled: () => control.cancelled,
    ));
  }

  Stream<ChatStreamEvent> _bookChatStreamOnce({
    required _ChatRequest control,
    required String bookId,
    required String message,
    required List<ChatMessage> history,
    String? sessionId,
    String? chapter,
    String? turnId,
  }) async* {
    final client = http.Client();
    control.client = client;
    var headersAccepted = false;
    try {
      final request = http.Request('POST', _uri('/v1/books/chat'))
        ..headers.addAll({
          ..._headers,
          'Accept': 'text/event-stream',
        })
        ..body = jsonEncode({
          'bookId': bookId,
          'message': message,
          if (sessionId != null && sessionId.isNotEmpty) 'sessionId': sessionId,
          if (turnId != null && turnId.isNotEmpty) 'turnId': turnId,
          if (chapter != null && chapter.isNotEmpty) 'chapter': chapter,
          'history': history
              .map((m) => {'role': m.role, 'content': m.content})
              .toList(),
        });
      final res =
          await client.send(request).timeout(const Duration(seconds: 25));
      if (res.statusCode >= 400) {
        final raw = await res.stream.bytesToString();
        String error = '问书失败';
        try {
          error = (jsonDecode(raw)['error'] ?? error).toString();
        } catch (_) {}
        throw ApiException(error);
      }
      headersAccepted = true;
      yield* streamWenxiangSseEventsRequireDone(
        byteStream: res.stream,
        client: client,
        throwIfCancelled: () {
          if (control.cancelled) throw const OperationCancelled();
        },
      );
    } catch (err) {
      if (control.cancelled || err is OperationCancelled) {
        throw const OperationCancelled();
      }
      if (headersAccepted && err is SseHeartbeatStale) {
        throw AcceptedChatDrop(Exception(err.toString()));
      }
      if (headersAccepted) throw AcceptedChatDrop(err);
      rethrow;
    } finally {
      if (identical(control.client, client)) control.client = null;
      client.close();
    }
  }

  Future<void> warmChatSession(
    String owner,
    String repo, {
    String? sessionId,
  }) async {
    final res = await http
        .post(
          _uri('/v1/repos/$owner/$repo/sessions/warm'),
          headers: _headers,
          body: jsonEncode({
            if (sessionId != null && sessionId.isNotEmpty)
              'sessionId': sessionId,
          }),
        )
        .timeout(const Duration(seconds: 45));
    if (res.statusCode >= 400) {
      await _json(res, fallback: '预热失败');
    }
  }

  Stream<ChatStreamEvent> _retryBeforeVisible(
    Stream<ChatStreamEvent> Function() open, {
    required bool Function() cancelled,
  }) async* {
    await BackgroundWork.acquire();
    try {
      var failures = 0;
      while (true) {
        var sawText = false;
        var sawEvent = false;
        try {
          await for (final event in open()) {
            sawEvent = true;
            if (chatEventHasVisibleText(event)) sawText = true;
            yield event;
          }
          return;
        } catch (err) {
          failures += 1;
          if (!shouldRetryChatStreamBeforeText(
            sawText: sawText,
            sawEvent: sawEvent,
            failures: failures,
            cancelled: cancelled(),
            error: err,
          )) {
            if (cancelled() || err is OperationCancelled) {
              throw const OperationCancelled();
            }
            rethrow;
          }
          await _waitToRetry(chatStreamRetryDelay(failures), cancelled);
        }
      }
    } finally {
      await BackgroundWork.release();
    }
  }

  Future<void> _waitToRetry(Duration total, bool Function() cancelled) async {
    const slice = Duration(milliseconds: 200);
    var left = total;
    while (left > Duration.zero) {
      if (cancelled()) throw const OperationCancelled();
      final step = left < slice ? left : slice;
      await Future<void>.delayed(step);
      left -= step;
    }
  }

  Future<ChatImageAttachment> uploadChatImage({
    required Uint8List bytes,
    required String mimeType,
  }) async {
    final res = await http
        .post(
          _uri('/v1/chat/images'),
          headers: {
            'X-Wenxiang-Key': apiKey,
            'ngrok-skip-browser-warning': 'true',
            'Content-Type': mimeType,
          },
          body: bytes,
        )
        .timeout(const Duration(seconds: 60));
    final body = await _json(res, fallback: '上传图片失败');
    final id = (body['id'] ?? '').toString().trim();
    if (id.isEmpty) throw ApiException('上传图片失败');
    ChatImageCache.put(id, bytes);
    return ChatImageAttachment(
      id: id,
      mimeType: (body['mimeType'] ?? mimeType).toString(),
    );
  }

  Future<Uint8List> fetchChatImage(String id) async {
    final cached = ChatImageCache.get(id);
    if (cached != null) return cached;
    return _chatImageRequests.putIfAbsent(
      id,
      () => _downloadChatImage(id).whenComplete(() {
        _chatImageRequests.remove(id);
      }),
    );
  }

  Future<Uint8List> _downloadChatImage(String id) async {
    final res = await http.get(
      _uri('/v1/chat/images/${Uri.encodeComponent(id)}'),
      headers: {
        'X-Wenxiang-Key': apiKey,
        'ngrok-skip-browser-warning': 'true',
      },
    ).timeout(const Duration(seconds: 30));
    if (res.statusCode >= 400) throw ApiException('图片加载失败');
    ChatImageCache.put(id, res.bodyBytes);
    return res.bodyBytes;
  }

  Future<String> createTemporaryChat() async {
    final res = await http.post(_uri('/v1/temporary-chats'), headers: _headers)
        .timeout(const Duration(seconds: 15));
    final data = await _json(res, fallback: '创建临时会话失败');
    final id = data['id']?.toString() ?? '';
    if (id.isEmpty) throw ApiException('创建临时会话失败');
    return id;
  }

  Future<Map<String, dynamic>> temporaryChatRequest(String id, {String method = 'GET', String suffix = '', Map<String, dynamic>? body}) async {
    final resource = Uri.parse(suffix);
    final request = http.Request(method, _uri('/v1/temporary-chats/${Uri.encodeComponent(id)}${resource.path}', resource.queryParameters.isEmpty ? null : resource.queryParameters))
      ..headers.addAll(_headers);
    if (body != null) request.body = jsonEncode(body);
    final client = http.Client();
    try {
      final response = await http.Response.fromStream(await client.send(request)).timeout(const Duration(seconds: 55));
      return _json(response, fallback: '临时会话操作失败');
    } finally { client.close(); }
  }

  Uri temporaryFileUri(String id, String relative, String token) => Uri.parse(baseUrl).resolve('/temporary-files/${Uri.encodeComponent(id)}/${relative.split('/').map(Uri.encodeComponent).join('/')}').replace(queryParameters: {'token': token});

  http.Client? _temporaryVoiceClient;
  void cancelTemporaryVoice() { _temporaryVoiceClient?.close(); _temporaryVoiceClient = null; }

  Stream<ChatStreamEvent> temporaryVoiceStream(String id, String message) async* {
    final client = http.Client();
    _temporaryVoiceClient = client;
    try {
      final request = http.Request('POST', _uri('/v1/temporary-chats/${Uri.encodeComponent(id)}/voice-turn'))
        ..headers.addAll({..._headers, 'Accept': 'text/event-stream'})
        ..body = jsonEncode({'message': message});
      final res = await client.send(request).timeout(const Duration(seconds: 25));
      if (res.statusCode >= 400) throw ApiException('临时语音失败（${res.statusCode}）');
      yield* streamWenxiangSseEventsRequireDone(byteStream: res.stream, client: client, throwIfCancelled: () {});
    } finally { if (identical(_temporaryVoiceClient, client)) _temporaryVoiceClient = null; client.close(); }
  }

  Future<void> pingTemporaryChat(String id) async {
    final res = await http.post(_uri('/v1/temporary-chats/${Uri.encodeComponent(id)}/ping'), headers: _headers)
        .timeout(const Duration(seconds: 10));
    await _json(res, fallback: '临时会话已结束');
  }

  Future<void> closeTemporaryChat(String id) async {
    try {
      await http.delete(_uri('/v1/temporary-chats/${Uri.encodeComponent(id)}'), headers: _headers)
          .timeout(const Duration(seconds: 10));
    } catch (_) {}
  }

  Future<void> stopTemporaryChat(String id) async {
    final res = await http.post(_uri('/v1/temporary-chats/${Uri.encodeComponent(id)}/stop'), headers: _headers)
        .timeout(const Duration(seconds: 10));
    await _json(res, fallback: '停止失败');
  }

  Stream<ChatStreamEvent> temporaryChatStream(String id, String message, {String? model, List<String> images = const []}) async* {
    final client = http.Client();
    try {
      final request = http.Request('POST', _uri('/v1/temporary-chats/${Uri.encodeComponent(id)}/turn'))
        ..headers.addAll({..._headers, 'Accept': 'text/event-stream'})
        ..body = jsonEncode({'message': message, if (model != null) 'model': model, if (images.isNotEmpty) 'images': images});
      final res = await client.send(request).timeout(const Duration(seconds: 25));
      if (res.statusCode >= 400) {
        final raw = await res.stream.bytesToString();
        String error = '临时会话失败';
        try { error = (jsonDecode(raw)['error'] ?? error).toString(); } catch (_) {}
        throw ApiException(error);
      }
      yield* streamWenxiangSseEventsRequireDone(
        byteStream: res.stream, client: client, throwIfCancelled: () {},
      );
    } finally {
      client.close();
    }
  }

  Stream<ChatStreamEvent> chatStream({
    required String owner,
    required String repo,
    required String message,
    required List<ChatMessage> history,
    String? sessionId,
    bool agentMode = false,
    String? turnId,
    List<ChatImageAttachment> images = const [],
  }) {
    final control = _ChatRequest(turnId);
    final key = sessionId?.trim().isNotEmpty == true ? sessionId!.trim() : _mintChatRequestId();
    _chatRequests[key] = control;
    return _trackedChatStream(control, key, () => _retryBeforeVisible(
      () => _chatStreamOnce(
        control: control,
        owner: owner,
        repo: repo,
        message: message,
        history: history,
        sessionId: sessionId,
        agentMode: agentMode,
        turnId: turnId,
        images: images,
      ),
      cancelled: () => control.cancelled,
    ));
  }

  Stream<ChatStreamEvent> _trackedChatStream(
    _ChatRequest control, String key, Stream<ChatStreamEvent> Function() open,
  ) async* {
    try {
      await for (final event in open()) {
        final id = event.sessionId;
        if (id != null && id.isNotEmpty) _chatRequests[id] = control;
        yield event;
      }
    } on OperationCancelled {
      // An explicit stop ends this stream normally, including while a listener
      // is cancelling its subscription. Do not leak an async cancellation error.
    } finally {
      _chatRequests.removeWhere((key, request) => identical(request, control));
    }
  }

  String _mintChatRequestId() => 'request-${DateTime.now().microsecondsSinceEpoch}-${_chatRequests.length}';

  Stream<ChatStreamEvent> _chatStreamOnce({
    required _ChatRequest control,
    required String owner,
    required String repo,
    required String message,
    required List<ChatMessage> history,
    String? sessionId,
    bool agentMode = false,
    String? turnId,
    List<ChatImageAttachment> images = const [],
  }) async* {
    final client = http.Client();
    control.client = client;
    var headersAccepted = false;
    try {
      final request = http.Request('POST', _uri('/v1/chat'))
        ..headers.addAll({
          ..._headers,
          'Accept': 'text/event-stream',
          'X-Wenxiang-Backfill': 'partial',
        })
        ..body = jsonEncode({
          'owner': owner,
          'repo': repo,
          'message': message,
          if (sessionId != null && sessionId.isNotEmpty) 'sessionId': sessionId,
          if (turnId != null && turnId.isNotEmpty) 'turnId': turnId,
          if (agentMode) 'agentMode': true,
          if (images.isNotEmpty)
            'images': images
                .map((image) => {'id': image.id, 'mimeType': image.mimeType})
                .toList(),
          'history': history
              .map((m) => {
                    'role': m.role,
                    'content': m.content,
                    if (m.images.isNotEmpty)
                      'images': m.images
                          .map((image) =>
                              {'id': image.id, 'mimeType': image.mimeType})
                          .toList(),
                  })
              .toList(),
        });
      final res =
          await client.send(request).timeout(const Duration(seconds: 25));
      if (res.statusCode >= 400) {
        final raw = await res.stream.bytesToString();
        String error = '问答失败';
        try {
          error = (jsonDecode(raw)['error'] ?? error).toString();
        } catch (_) {}
        throw ApiException(error);
      }
      headersAccepted = true;
      yield* streamWenxiangSseEventsRequireDone(
        byteStream: res.stream,
        client: client,
        throwIfCancelled: () {
          if (control.cancelled) throw const OperationCancelled();
        },
      );
    } catch (err) {
      if (control.cancelled || err is OperationCancelled) {
        throw const OperationCancelled();
      }
      if (headersAccepted && err is SseHeartbeatStale) {
        throw AcceptedChatDrop(Exception(err.toString()));
      }
      if (headersAccepted) throw AcceptedChatDrop(err);
      rethrow;
    } finally {
      if (identical(control.client, client)) control.client = null;
      client.close();
    }
  }

  Future<Map<String, dynamic>> startTunnel() async {
    final res = await http
        .post(_uri('/v1/tunnel/start'), headers: _headers)
        .timeout(const Duration(seconds: 15));
    return _json(res, fallback: '启动隧道失败');
  }

  Future<Map<String, dynamic>> stopTunnel() async {
    final res = await http
        .post(_uri('/v1/tunnel/stop'), headers: _headers)
        .timeout(const Duration(seconds: 15));
    return _json(res, fallback: '停止隧道失败');
  }

  Future<void> reportPresence(String state) async {
    try {
      await http
          .post(
            _uri('/v1/presence'),
            headers: _headers,
            body: jsonEncode({'state': state}),
          )
          .timeout(const Duration(seconds: 8));
    } catch (_) {}
  }

  Future<String?> finalChatAnswer({
    required String sessionId,
    required String turnId,
  }) async {
    final inbox = await fetchInbox();
    for (final row in (inbox['items'] as List? ?? const []).whereType<Map>()) {
      if (row['turnId'] != turnId || row['partial'] == true) continue;
      final session = row['sessionId']?.toString() ?? '';
      if (session.isNotEmpty && session != sessionId) continue;
      final answer = row['answer']?.toString().trim();
      if (answer != null && answer.isNotEmpty) return answer;
    }
    return null;
  }

  Future<Map<String, dynamic>> fetchInbox() async {
    final res = await http
        .get(_uri('/v1/inbox'), headers: _headers)
        .timeout(const Duration(seconds: 15));
    return _json(res, fallback: '读取通知中心失败');
  }

  Future<void> markInboxRead(String id) async {
    final res = await http
        .post(_uri('/v1/inbox/${Uri.encodeComponent(id)}/read'),
            headers: _headers)
        .timeout(const Duration(seconds: 12));
    if (res.statusCode >= 400) {
      await _json(res, fallback: '标记通知已读失败');
    }
  }
}

String _bookDownloadDebugSummary(Map<dynamic, dynamic> debug) {
  final parts = <String>[];
  void add(String key) {
    final v = debug[key];
    if (v == null) return;
    final text = v.toString().trim();
    if (text.isNotEmpty) parts.add('$key=$text');
  }

  add('httpStatus');
  add('pathKind');
  add('attempt');
  add('referer');
  final cookie = debug['cookie'];
  if (cookie is Map) {
    final names = cookie['names'];
    final count = cookie['count'];
    if (names is List && names.isNotEmpty) {
      parts.add('cookieNames=${names.take(8).join(",")}');
    } else if (count != null) {
      parts.add('cookieCount=$count');
    }
  }
  add('bodySnippet');
  return parts.join(' · ');
}

class TtsVoicePreview {
  const TtsVoicePreview({required this.pcm, required this.sampleRate});

  final Uint8List pcm;
  final int sampleRate;
}
