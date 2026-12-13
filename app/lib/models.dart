import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'voice/tts_voice_catalog.dart';

class ServerStatus {
  ServerStatus({
    required this.githubConnected,
    required this.githubLogin,
    required this.oauthReady,
    required this.callbackUrls,
    required this.deviceFlowReady,
    required this.cursorAvailable,
    required this.cursorEngine,
    required this.askEnginePreference,
    required this.askEngineBookPreference,
    required this.askEngineRepoPreference,
    this.cursorModel = 'grok-4.7-high-fast',
    this.bookAskReady = false,
    required this.tunnelUrl,
    required this.tunnelRunning,
    required this.tunnelError,
    required this.lanUrls,
    required this.workspaceRoot,
    this.voiceReady = false,
    this.voiceCall = false,
    this.voiceHint = '还没配语音密钥。请在本机问象服务的 .env 里配置。',
    this.voiceProfile = const VoiceServiceProfile(),
    this.publicReachable,
  });

  final bool githubConnected;
  final String githubLogin;
  final bool oauthReady;
  final List<String> callbackUrls;
  final bool deviceFlowReady;
  final bool cursorAvailable;
  final String cursorEngine;
  final String askEnginePreference;
  final String askEngineBookPreference;
  final String askEngineRepoPreference;
  final String cursorModel;
  final bool bookAskReady;
  final String tunnelUrl;
  final bool tunnelRunning;
  final String tunnelError;
  final List<String> lanUrls;
  final String workspaceRoot;
  final bool voiceReady;
  final bool voiceCall;
  final String voiceHint;
  final VoiceServiceProfile voiceProfile;
  final bool? publicReachable;

  factory ServerStatus.fromJson(Map<String, dynamic> json) {
    final github = json['github'] as Map<String, dynamic>? ?? {};
    final user = github['user'] as Map<String, dynamic>?;
    final cursor = json['cursor'] as Map<String, dynamic>? ?? {};
    final tunnel = json['tunnel'] as Map<String, dynamic>? ?? {};
    final workspace = json['workspace'] as Map<String, dynamic>? ?? {};
    final voice = json['voice'] as Map<String, dynamic>? ?? {};
    final books = json['books'] as Map<String, dynamic>? ?? {};
    final tunnelHealth = json['tunnelHealth'] as Map<String, dynamic>? ?? {};
    final reachable = tunnelHealth['reachable'] ?? tunnel['publicReachable'];
    return ServerStatus(
      githubConnected: github['connected'] == true ||
          github['connected'] == 'true' ||
          (user?['login'] ?? '').toString().trim().isNotEmpty,
      githubLogin: (user?['login'] ?? '').toString(),
      oauthReady: github['oauthReady'] == true,
      callbackUrls:
          ((github['callbackUrls'] as List?) ?? []).map((e) => e.toString()).toList(),
      deviceFlowReady: github['deviceFlowReady'] == true,
      cursorAvailable: cursor['available'] == true,
      cursorEngine: (cursor['engine'] ?? cursor['fallback'] ?? 'local-progress')
          .toString(),
      askEnginePreference: (cursor['preference'] ?? 'claude').toString(),
      askEngineBookPreference: ((cursor['preferences'] as Map?)?['book'] ??
              (json['books'] as Map?)?['preference'] ??
              cursor['preference'] ??
              'claude')
          .toString(),
      askEngineRepoPreference: ((cursor['preferences'] as Map?)?['repo'] ??
              cursor['preference'] ??
              'claude')
          .toString(),
      cursorModel: (cursor['cursorModel'] ?? 'grok-4.7-high-fast').toString(),
      bookAskReady: books['ready'] == true,
      tunnelUrl: (tunnel['publicUrl'] ?? '').toString(),
      tunnelRunning: tunnel['running'] == true,
      tunnelError: (tunnel['error'] ?? '').toString(),
      lanUrls: ((json['lanUrls'] as List?) ?? []).map((e) => e.toString()).toList(),
      workspaceRoot: (workspace['root'] ?? '').toString(),
      voiceReady: voice['ready'] == true,
      voiceCall: voice['call'] == true,
      voiceHint: voice['ready'] == true
          ? ''
          : (voice['hint'] ?? '还没配语音密钥。请在本机问象服务的 .env 里配置。').toString(),
      voiceProfile: VoiceServiceProfile.fromStatusJson(voice),
      publicReachable: reachable == true ? true : reachable == false ? false : null,
    );
  }
}

class RepoItem {
  RepoItem({
    required this.owner,
    required this.name,
    required this.fullName,
    required this.description,
    required this.privateRepo,
    required this.language,
    required this.pushedAt,
  });

  final String owner;
  final String name;
  final String fullName;
  final String description;
  final bool privateRepo;
  final String language;
  final String pushedAt;

  factory RepoItem.fromJson(Map<String, dynamic> json) {
    return RepoItem(
      owner: (json['owner'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      fullName: (json['fullName'] ?? '').toString(),
      description: (json['description'] ?? '').toString(),
      privateRepo: json['private'] == true,
      language: (json['language'] ?? '').toString(),
      pushedAt: (json['pushedAt'] ?? '').toString(),
    );
  }

  Map<String, dynamic> toJson() => {
        'owner': owner,
        'name': name,
        'fullName': fullName,
        'description': description,
        'private': privateRepo,
        'language': language,
        'pushedAt': pushedAt,
      };
}

class ChatSession {
  ChatSession({
    required this.id,
    required this.title,
    required this.createdAt,
    required this.updatedAt,
    required this.active,
  });

  final String id;
  final String title;
  final String createdAt;
  final String updatedAt;
  final bool active;

  factory ChatSession.fromJson(Map<String, dynamic> json) {
    return ChatSession(
      id: (json['id'] ?? '').toString(),
      title: (json['title'] ?? '新会话').toString(),
      createdAt: (json['createdAt'] ?? '').toString(),
      updatedAt: (json['updatedAt'] ?? '').toString(),
      active: json['active'] == true,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'createdAt': createdAt,
        'updatedAt': updatedAt,
        'active': active,
      };
}

/// Id for one sent question. Minted on the phone before the request goes out.
String mintTurnId() {
  final now = DateTime.now().microsecondsSinceEpoch.toRadixString(16);
  final rand = Random().nextInt(0x7fffffff).toRadixString(16);
  return 't$now$rand';
}

class ChatImageAttachment {
  const ChatImageAttachment({
    required this.id,
    required this.mimeType,
  });

  final String id;
  final String mimeType;

  factory ChatImageAttachment.fromJson(Map<String, dynamic> json) {
    return ChatImageAttachment(
      id: (json['id'] ?? '').toString().trim(),
      mimeType: (json['mimeType'] ?? 'image/jpeg').toString(),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'mimeType': mimeType,
      };
}

List<ChatImageAttachment> chatImagesFromJson(Object? raw) {
  if (raw is! List) return const [];
  final out = <ChatImageAttachment>[];
  for (final item in raw) {
    if (item is! Map) continue;
    final image = ChatImageAttachment.fromJson(Map<String, dynamic>.from(item));
    if (image.id.isEmpty) continue;
    out.add(image);
  }
  return List<ChatImageAttachment>.unmodifiable(out);
}

enum ChatTurnOutcome { stopped, queueCancelled, timedOut }

class ChatMessage {
  ChatMessage({
    required this.role,
    required this.content,
    this.engine,
    this.streaming = false,
    this.via,
    this.turnId,
    this.outcome,
    this.taskCompleted = false,
    List<ChatImageAttachment> images = const [],
    List<ChatMessage> steers = const [],
  }) : images = List<ChatImageAttachment>.unmodifiable(images),
       steers = List<ChatMessage>.of(steers);

  final String role;
  String content;
  String? engine;
  bool streaming;
  /// `voice` for spoken input; null for typed chat.
  String? via;
  /// Identifies the user question and any error associated with that question.
  final String? turnId;
  ChatTurnOutcome? outcome;
  bool taskCompleted;
  final List<ChatImageAttachment> images;
  final List<ChatMessage> steers;

  factory ChatMessage.fromJson(Map<String, dynamic> json) {
    final rawTurn = json['turnId']?.toString().trim() ?? '';
    return ChatMessage(
      role: (json['role'] ?? '').toString(),
      content: (json['content'] ?? '').toString(),
      engine: json['engine']?.toString(),
      via: json['via']?.toString(),
      turnId: rawTurn.isEmpty ? null : rawTurn,
      outcome: ChatTurnOutcome.values
          .where((outcome) => outcome.name == json['outcome'])
          .firstOrNull,
      taskCompleted: json['taskCompleted'] == true,
      images: chatImagesFromJson(json['images']),
      steers: (json['steers'] as List? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(ChatMessage.fromJson)
          .toList(),
    );
  }

  Map<String, dynamic> toJson() => {
        'role': role,
        'content': content,
        if (engine != null && engine!.isNotEmpty) 'engine': engine,
        if (via != null && via!.isNotEmpty) 'via': via,
        if (turnId != null && turnId!.isNotEmpty) 'turnId': turnId,
        if (outcome != null) 'outcome': outcome!.name,
        if (taskCompleted) 'taskCompleted': true,
        if (images.isNotEmpty) 'images': images.map((image) => image.toJson()).toList(),
        if (steers.isNotEmpty) 'steers': steers.map((message) => message.toJson()).toList(),
      };
}

class ChatStreamEvent {
  ChatStreamEvent({
    required this.type,
    this.text = '',
    this.engine,
    this.error,
    this.sessionId,
    this.phase,
    this.detail,
    this.code,
    this.hint,
    this.pcm,
    this.sampleRate,
    this.audioFormat,
    this.codec,
    this.payload,
  });

  final String type;
  final String text;
  final String? engine;
  final String? error;
  final String? sessionId;
  final String? phase;
  final String? detail;
  final String? code;
  final String? hint;
  final Uint8List? pcm;
  final int? sampleRate;
  /// `pcm` or `mp3` (book voice SSE).
  final String? audioFormat;
  /// `gzip` when PCM payload is compressed.
  final String? codec;
  /// Raw SSE object for ask/plan cards.
  final Map<String, dynamic>? payload;

  static ChatStreamEvent? fromSse(String raw) {
    final lines = raw.split('\n');
    final data = lines
        .where((line) => line.startsWith('data:'))
        .map((line) => line.substring(5).trim())
        .join();
    if (data.isEmpty) return null;
    try {
      final json = jsonDecode(data);
      if (json is! Map) return null;
      Uint8List? pcm;
      final pcmRaw = json['pcm'];
      final audioRaw = json['audio'];
      if (pcmRaw is String && pcmRaw.isNotEmpty) {
        pcm = base64Decode(pcmRaw);
      } else if (audioRaw is String && audioRaw.isNotEmpty) {
        pcm = base64Decode(audioRaw);
      }
      final type = (json['type'] ?? '').toString();
      return ChatStreamEvent(
        type: type,
        text: (json['text'] ?? json['answer'] ?? '').toString(),
        engine: json['engine']?.toString(),
        error: json['error']?.toString(),
        sessionId: json['sessionId']?.toString(),
        phase: json['phase']?.toString(),
        detail: json['detail']?.toString(),
        code: json['code']?.toString(),
        hint: json['hint']?.toString(),
        pcm: pcm,
        sampleRate: json['rate'] is int ? json['rate'] as int : int.tryParse('${json['rate']}'),
        audioFormat: json['format']?.toString(),
        codec: json['codec']?.toString(),
        payload: type == 'ask' || type == 'plan' ? Map<String, dynamic>.from(json) : null,
      );
    } catch (_) {
      return null;
    }
  }
}

class DeviceStart {
  DeviceStart({
    required this.deviceCode,
    required this.userCode,
    required this.verificationUri,
    required this.interval,
  });

  final String deviceCode;
  final String userCode;
  final String verificationUri;
  final int interval;
}

class OAuthStart {
  OAuthStart({
    required this.state,
    required this.authorizeUrl,
    required this.redirectUri,
  });

  final String state;
  final String authorizeUrl;
  final String redirectUri;
}

class CheckoutResult {
  CheckoutResult({required this.path, required this.branch, required this.head});

  final String path;
  final String branch;
  final String head;
}

/// Chapter / TOC titles: drop leftover Calibre tags and emphasis markers.
String sanitizeBookDisplayTitle(String title) {
  var out = title.replaceAll(RegExp(r'<[^>]+>', caseSensitive: false), ' ');
  out = out.replaceAll('**', '').replaceAll('__', '').replaceAll(RegExp(r'`+'), '');
  return out.replaceAll(RegExp(r'\s+'), ' ').trim();
}

class BookChapterEntry {
  const BookChapterEntry({
    required this.index,
    required this.file,
    required this.title,
    this.level = 0,
    this.href,
  });

  final int index;
  final String file;
  final String title;
  final int level;
  final String? href;

  factory BookChapterEntry.fromJson(Map<String, dynamic> json) {
    final hrefRaw = (json['href'] ?? '').toString().trim();
    return BookChapterEntry(
      index: (json['index'] as num?)?.toInt() ?? 0,
      file: (json['file'] ?? '').toString(),
      title: sanitizeBookDisplayTitle((json['title'] ?? '').toString()),
      level: (json['level'] as num?)?.toInt() ?? 0,
      href: hrefRaw.isEmpty ? null : hrefRaw,
    );
  }
}

class BookTocEntry {
  BookTocEntry({
    required this.index,
    required this.title,
    this.level = 0,
  });

  final int index;
  final String title;
  final int level;

  factory BookTocEntry.fromJson(Map<String, dynamic> json) {
    return BookTocEntry(
      index: (json['index'] as num?)?.toInt() ?? 0,
      title: sanitizeBookDisplayTitle((json['title'] ?? '').toString()),
      level: (json['level'] as num?)?.toInt() ?? 0,
    );
  }
}

class BookReadingManifest {
  BookReadingManifest({
    required this.bookId,
    required this.title,
    required this.author,
    required this.converter,
    required this.chapters,
    required this.toc,
  });

  final String bookId;
  final String title;
  final String author;
  final String converter;
  final List<BookChapterEntry> chapters;
  final List<BookTocEntry> toc;

  factory BookReadingManifest.fromJson(Map<String, dynamic> json) {
    final chapters = (json['chapters'] as List?) ?? [];
    final tocRaw = (json['toc'] as List?) ?? chapters;
    return BookReadingManifest(
      bookId: (json['bookId'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      author: (json['author'] ?? '').toString(),
      converter: (json['converter'] ?? 'plain').toString(),
      chapters: chapters
          .map((e) => BookChapterEntry.fromJson(Map<String, dynamic>.from(e as Map)))
          .toList(),
      toc: tocRaw
          .map((e) => BookTocEntry.fromJson(Map<String, dynamic>.from(e as Map)))
          .toList(),
    );
  }
}

class StaticFileItem {
  StaticFileItem({
    required this.path,
    required this.name,
    required this.size,
    required this.downloadUrl,
    this.mtime,
  });

  final String path;
  final String name;
  final int size;
  final String downloadUrl;
  /// ISO-8601 from the server (file mtime on disk).
  final String? mtime;

  factory StaticFileItem.fromJson(Map<String, dynamic> json) {
    final rawMtime = json['mtime'];
    return StaticFileItem(
      path: (json['path'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      size: json['size'] is int ? json['size'] as int : int.tryParse('${json['size']}') ?? 0,
      downloadUrl: (json['downloadUrl'] ?? '').toString(),
      mtime: rawMtime == null ? null : rawMtime.toString().trim(),
    );
  }
}

class StaticLibrary {
  StaticLibrary({required this.dir, required this.files});

  final String dir;
  final List<StaticFileItem> files;
}

class BookItem {
  BookItem({
    required this.id,
    required this.filename,
    required this.title,
    required this.author,
    required this.language,
    required this.size,
    required this.modifiedAt,
    required this.hasCover,
  });

  final String id;
  final String filename;
  final String title;
  final String author;
  final String language;
  final int size;
  final String modifiedAt;
  final bool hasCover;

  factory BookItem.fromJson(Map<String, dynamic> json) {
    return BookItem(
      id: (json['id'] ?? '').toString(),
      filename: (json['filename'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      author: (json['author'] ?? '').toString(),
      language: (json['language'] ?? '').toString(),
      size: (json['size'] as num?)?.toInt() ?? 0,
      modifiedAt: (json['modifiedAt'] ?? '').toString(),
      hasCover: json['hasCover'] == true,
    );
  }
}

class BookSearchResult {
  BookSearchResult({
    required this.source,
    required this.sourceLabel,
    required this.title,
    required this.author,
    required this.year,
    required this.format,
    required this.downloadUrl,
    this.size = '',
    this.detailUrl,
  });

  /// 搜书源标识（当前产品仅用 `annas` / 内置浏览器）
  final String source;
  /// 给用户看的来源名称（如「安娜的档案」）
  final String sourceLabel;
  final String title;
  final String author;
  final String year;
  /// 固定为 "epub"
  final String format;
  final String size;
  /// 后端下载端点所需的 URL
  final String downloadUrl;
  /// 详情页链接（可选，给"在浏览器查看"用）
  final String? detailUrl;

  factory BookSearchResult.fromJson(Map<String, dynamic> json) {
    final rawDetail = (json['detailUrl'] as String?)?.trim() ?? '';
    return BookSearchResult(
      source: (json['source'] ?? '').toString(),
      sourceLabel: (json['sourceLabel'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      author: (json['author'] ?? '').toString(),
      year: (json['year'] ?? '').toString(),
      format: (json['format'] ?? '').toString(),
      size: (json['size'] ?? '').toString(),
      downloadUrl: (json['downloadUrl'] ?? '').toString(),
      detailUrl: rawDetail.isEmpty ? null : rawDetail,
    );
  }
}

class BookDownloadProgress {
  BookDownloadProgress({
    required this.phase,
    required this.bytesReceived,
    this.bytesTotal,
  });

  final String phase;
  final int bytesReceived;
  final int? bytesTotal;

  factory BookDownloadProgress.fromJson(Map<String, dynamic> json) {
    final total = json['bytesTotal'];
    return BookDownloadProgress(
      phase: (json['phase'] ?? 'downloading').toString(),
      bytesReceived: (json['bytesReceived'] as num?)?.toInt() ?? 0,
      bytesTotal: total == null ? null : (total as num).toInt(),
    );
  }
}

class BookDownloadResult {
  BookDownloadResult({
    required this.filename,
    required this.path,
    required this.size,
    required this.source,
  });

  final String filename;
  final String path;
  final int size;
  final String source;

  factory BookDownloadResult.fromJson(Map<String, dynamic> json) {
    return BookDownloadResult(
      filename: (json['filename'] ?? '').toString(),
      path: (json['path'] ?? '').toString(),
      size: (json['size'] as num?)?.toInt() ?? 0,
      source: (json['source'] ?? '').toString(),
    );
  }
}

class CheckoutSyncStatus {
  CheckoutSyncStatus({
    required this.present,
    required this.upToDate,
    required this.syncState,
    required this.behind,
    required this.path,
  });

  final bool present;
  final bool upToDate;
  final String syncState;
  final int behind;
  final String path;

  factory CheckoutSyncStatus.fromJson(Map<String, dynamic> json) {
    return CheckoutSyncStatus(
      present: json['present'] == true,
      upToDate: json['upToDate'] == true,
      syncState: (json['syncState'] ?? '').toString(),
      behind: (json['behind'] as num?)?.toInt() ?? 0,
      path: (json['path'] ?? '').toString(),
    );
  }
}
