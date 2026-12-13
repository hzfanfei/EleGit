import 'dart:async';

import 'package:flutter/foundation.dart';

import '../api/wenxiang_api.dart';
import '../copy/errors.dart';
import '../models.dart';
import '../persist/app_memory.dart';
import '../persist/chat_backfill.dart';
import '../persist/turn_answers.dart' show mergeFinalTurnAnswer;
import '../utils/notification_center.dart';
import '../utils/task_completion.dart';
import '../voice/background_work.dart';

/// Owns executions independently of routes. Each API connection has its own pool.
class RunningSessions extends ChangeNotifier {
  RunningSessions._(this.api) {
    chatBackfillTick.addListener(_mergeBackfill);
  }

  void _mergeBackfill() {
    for (final repo in _repos.values) {
      repo.mergeSaved();
    }
    changed();
  }

  static final _pools = Expando<RunningSessions>();
  static final _testPools = <RunningSessions>[];
  static RunningSessions of(WenxiangApi api) {
    if (_pools[api] case final existing?) return existing;
    final pool = RunningSessions._(api);
    _pools[api] = pool;
    assert(() {
      _testPools.add(pool);
      return true;
    }());
    return pool;
  }

  @visibleForTesting
  static void stopAllForTesting() {
    for (final pool in _testPools) {
      pool.stopAll();
      chatBackfillTick.removeListener(pool._mergeBackfill);
    }
    _testPools.clear();
  }

  final WenxiangApi api;
  final Map<String, RunningRepo> _repos = {};
  final Map<String, SessionExecution> _executions = {};

  RunningRepo repo(RepoItem repo, AppMemory? memory) {
    final state =
        _repos.putIfAbsent(repo.fullName, () => RunningRepo(repo, memory));
    state.mergeSaved();
    return state;
  }

  SessionExecution? execution(String? id) => _executions[id];
  List<SessionExecution> get active =>
      _executions.values.toSet().where((task) => task.busy).toList();

  SessionExecution session(RunningRepo repo, String id, bool agentMode) {
    final task = _executions.putIfAbsent(
        id, () => SessionExecution(this, repo, id, agentMode));
    if (!task.busy) task.agentMode = agentMode;
    return task;
  }

  void changed() => notifyListeners();

  void discard() {
    stopAll();
    chatBackfillTick.removeListener(_mergeBackfill);
    for (final repo in _repos.values) { repo.transcripts.clear(); repo.sessions.clear(); }
    _repos.clear(); _executions.clear(); _testPools.remove(this);
  }

  @visibleForTesting
  void stopAll() {
    for (final execution in _executions.values) {
      execution.stop();
    }
  }
}

class RunningRepo {
  RunningRepo(this.repo, this.memory) {
    final saved = memory?.loadChats(repo.fullName);
    sessions.addAll(saved?.sessions ?? []);
    transcripts.addAll(saved?.transcripts ?? {});
    activeId = saved?.activeId;
  }

  final RepoItem repo;
  final AppMemory? memory;
  final List<ChatSession> sessions = [];
  final Map<String, List<ChatMessage>> transcripts = {};
  String? activeId;
  final Set<String> _removedIds = {};
  final Set<String> _streamingTurns = {};

  bool isSessionRemoved(String id) => _removedIds.contains(id);

  void removeSession(String id) {
    _removedIds.add(id);
    sessions.removeWhere((s) => s.id == id);
    transcripts.remove(id);
  }

  // Merge notices into existing lists, preserving queued/current message identity.
  void mergeSaved() {
    final saved = memory?.loadChats(repo.fullName);
    if (saved == null) return;
    for (final session in saved.sessions) {
      if (!_removedIds.contains(session.id) &&
          !sessions.any((s) => s.id == session.id)) {
        sessions.add(session);
      }
    }
    for (final entry in saved.transcripts.entries) {
      if (_removedIds.contains(entry.key)) continue;
      final local = transcripts.putIfAbsent(entry.key, () => []);
      ChatMessage? user;
      for (final message in entry.value) {
        if (message.role == 'user') {
          user = message;
          // Only restore missing turns when importing an entirely new session.
          continue;
        }
        if (message.role != 'assistant' || user?.turnId == null) continue;
        // The live row owns this turn until its stream settles. Keep inbox
        // backfill in storage so reconnect recovery can still read it.
        if (_streamingTurns.contains(user!.turnId)) continue;
        final at = indexOfTurn(local, user.turnId!);
        if (at < 0) continue;
        if (user.outcome == ChatTurnOutcome.timedOut) {
          insertTurnAnswer(local, at, message.content,
              taskCompleted: message.taskCompleted);
        } else {
          mergeFinalTurnAnswer(local, at, message.content,
              taskCompleted: message.taskCompleted);
        }
      }
      if (local.isEmpty) local.addAll(entry.value);
    }
  }

  Future<void> persist() async {
    mergeSaved();
    await memory?.saveChats(
        repo.fullName,
        RepoChatStore(
          sessions: sessions,
          activeId: activeId,
          transcripts: transcripts,
        ));
  }
}

class SessionExecution {
  SessionExecution(this.pool, this.repo, this.sessionId, this.agentMode);

  final RunningSessions pool;
  final RunningRepo repo;
  String sessionId;
  bool agentMode;
  final List<ChatMessage> queued = [];
  ChatMessage? current;
  bool busy = false;
  bool stopped = false;
  bool holding = false;
  bool pollOk = true;
  final _replyText = ValueNotifier<String>('');
  ValueListenable<String> get replyText => _replyText;
  String get text => _replyText.value;
  String activity = '';
  String phase = 'connect';
  String? engine;
  bool _taskCompleted = false;
  ChatStreamEvent? decision;
  Timer? _pollTimer;
  Timer? _holdTimeout;
  Completer<void>? _pollWait;
  StreamSubscription<ChatStreamEvent>? _subscription;
  Completer<void>? _streamDone;
  Completer<void>? _steering;
  ({ChatMessage message, Completer<void> done})? _queueEdit;
  bool _steerReady = false;

  List<ChatMessage> get messages =>
      repo.transcripts.putIfAbsent(sessionId, () => []);
  String get title => current?.content ?? '会话';
  int? get userIndex => current == null ? null : messages.indexOf(current!);
  bool get steering => _steering != null;
  bool get canSteer => _steerReady && !steering && !stopped &&
      !holding && decision == null && current?.turnId != null;

  Future<void> steer(ChatMessage question, ChatMessage instruction) async {
    if (!canSteer || current != question) {
      throw ApiException('这一轮已结束或暂时无法引导');
    }
    final done = _steering = Completer<void>();
    pool.changed();
    try {
      await pool.api.steerChat(
        sessionId: sessionId,
        turnId: question.turnId!,
        message: instruction.content,
        images: instruction.images,
      );
      queued.remove(instruction);
      repo.transcripts[sessionId]?.remove(instruction);
      instruction.outcome = null;
      question.steers.add(instruction);
      pool.changed();
      await repo.persist();
    } finally {
      _steering = null;
      done.complete();
      pool.changed();
    }
  }

  VoidCallback? pauseQueuedEdit(ChatMessage message) {
    if (_queueEdit != null || !queued.contains(message)) return null;
    final edit = (message: message, done: Completer<void>());
    _queueEdit = edit;
    return () {
      if (_queueEdit != edit) return;
      _queueEdit = null;
      edit.done.complete();
    };
  }

  void enqueue(ChatMessage message) {
    queued.add(message);
    if (!busy) _start();
    pool.changed();
  }

  void _start() {
    busy = true;
    stopped = false;
    unawaited(_drain());
  }

  void stop() {
    if (!busy || stopped) return;
    stopped = true;
    _queueEdit?.done.complete();
    _queueEdit = null;
    _holdTimeout?.cancel();
    for (final question in queued) {
      question.outcome = ChatTurnOutcome.queueCancelled;
    }
    queued.clear();
    final question = current;
    if (question != null) {
      question.outcome = ChatTurnOutcome.stopped;
      pool.api.cancelChat(sessionId: sessionId, turnId: question.turnId);
    }
    unawaited(_subscription?.cancel().catchError((Object _) {}));
    _completeStream();
    _wakePoll();
    pool.changed();
  }

  void _completeStream() {
    final done = _streamDone;
    if (done != null && !done.isCompleted) done.complete();
  }

  void _wakePoll() {
    _pollTimer?.cancel();
    final wait = _pollWait;
    if (wait != null && !wait.isCompleted) wait.complete();
  }

  Future<void> _drain() async {
    await BackgroundWork.acquire();
    try {
      while (queued.isNotEmpty &&
          !stopped &&
          !repo._removedIds.contains(sessionId)) {
        final edit = _queueEdit;
        final waiting = _steering ?? (edit?.message == queued.first ? edit?.done : null);
        if (waiting != null) {
          pool.changed();
          await waiting.future;
          continue;
        }
        final question = queued.removeAt(0);
        current = question;
        if (question.turnId != null) repo._streamingTurns.add(question.turnId!);
        _replyText.value = '';
        _taskCompleted = false;
        activity = '';
        phase = 'connect';
        holding = false;
        pollOk = true;
        decision = null;
        _steerReady = false;
        engine = null;
        pool.changed();
        Object? failure;
        try {
          await _run();
        } catch (error) {
          if (!stopped) failure = error;
        }
        _steerReady = false;
        await _steering?.future;
        if (repo._removedIds.contains(sessionId)) break;
        final answer = parseTaskCompletion(text);
        final at = messages.indexOf(question);
        if (at >= 0 &&
            insertTurnAnswer(messages, at, answer.text,
                taskCompleted: _taskCompleted || answer.completed)) {
          // Preserve the engine label on the answer stored for this turn.
          final reply =
              messages.skip(at + 1).firstWhere((m) => m.role == 'assistant');
          reply.engine = engine;
        }
        if (at >= 0 && failure != null) {
          if (!pool.api.ephemeral) recordClientError(failure, kind: 'chat');
          final next =
              messages.indexWhere((message) => message.role == 'user', at + 1);
          messages.insert(
            next < 0 ? messages.length : next,
            ChatMessage(
                role: 'error',
                content: failure.toString(),
                turnId: question.turnId),
          );
        }
        repo._streamingTurns.remove(question.turnId);
        current = null;
        decision = null;
        if (!stopped) await repo.persist();
        if (pool.api.ephemeral &&
            (answer.text.isNotEmpty || _taskCompleted || answer.completed) &&
            failure == null &&
            question.outcome == null) {
          unawaited(
              NotificationCenter.instance.notifyTemporaryFinish(sessionId));
        }
      }
      if (stopped) await repo.persist();
    } finally {
      repo._streamingTurns.remove(current?.turnId);
      busy = false;
      holding = false;
      current = null;
      decision = null;
      _replyText.value = '';
      if (queued.isNotEmpty && !repo._removedIds.contains(sessionId)) _start();
      pool.changed();
      await BackgroundWork.release();
    }
  }

  Future<void> _run() async {
    var accepted = false;
    var finished = false;
    Object? failure;
    final at = messages.indexOf(current!);
    final done = Completer<void>();
    _streamDone = done;
    _subscription = pool.api
        .chatStream(
      owner: repo.repo.owner,
      repo: repo.repo.name,
      message: current!.content.trim().isEmpty ? '请看附图。' : current!.content,
      history: messages.take(at + 1).where((m) =>
          m.role != 'error' && m.outcome != ChatTurnOutcome.queueCancelled)
          .expand((message) => [message, ...message.steers]).toList(),
      sessionId: sessionId,
      agentMode: agentMode,
      turnId: current!.turnId,
      images: current!.images,
    )
        .listen((event) {
      if (stopped) return;
      accepted = true;
      final id = event.sessionId;
      final sessionChanged = id != null && id.isNotEmpty && id != sessionId;
      if (sessionChanged) {
        final transcript = repo.transcripts.remove(sessionId);
        sessionId = id;
        if (transcript != null) repo.transcripts[id] = transcript;
        pool._executions[id] = this;
      }
      final previousEngine = engine;
      if (event.engine != null) engine = event.engine;
      switch (event.type) {
        case 'steerReady':
          _steerReady = true;
        case 'steerClosed':
          _steerReady = false;
        case 'delta':
          _replyText.value += event.text;
          if (!sessionChanged && engine == previousEngine) return;
        case 'done':
          _steerReady = false;
          if (event.text.isNotEmpty) _replaceReplyText(event.text);
          finished = true;
          activity = '';
        case 'status':
          if (event.phase == 'activity' ||
              (event.detail?.isNotEmpty ?? false)) {
            activity = event.detail ?? '';
          }
          if (event.phase != null && event.phase != 'activity') {
            phase = event.phase!;
          }
        case 'start':
          phase = 'repo';
        case 'ask':
        case 'plan':
          decision = event;
        case 'error':
          _steerReady = false;
          failure = ApiException(event.error ?? '问答失败');
      }
      pool.changed();
    }, onError: (Object error) {
      failure = error;
      _completeStream();
    }, onDone: _completeStream);
    await done.future;
    _subscription = null;
    _streamDone = null;
    _steerReady = false;
    if (stopped) return;
    final cause = failure is AcceptedChatDrop
        ? (failure as AcceptedChatDrop).cause
        : failure;
    if (!finished &&
        (failure is AcceptedChatDrop ||
            (accepted && (failure == null || isChatTransportDrop(cause!))))) {
      final received = await _hold();
      if (!received && !stopped) current!.outcome = ChatTurnOutcome.timedOut;
    } else if (failure != null) {
      throw failure!;
    }
  }

  void _replaceReplyText(String next) {
    _taskCompleted |= parseTaskCompletion(text).completed;
    _replyText.value = next;
  }

  Future<bool> _hold() async {
    holding = true;
    phase = 'hold';
    var expired = false;
    _holdTimeout = Timer(const Duration(minutes: 12), () {
      expired = true;
      _wakePoll();
    });
    pool.changed();
    try {
      while (!stopped && !expired) {
        try {
          final response = await pool.api.fetchInbox();
          if (stopped) return false;
          pollOk = true;
          final rows = ((response['items'] as List?) ?? [])
              .whereType<Map>()
              .map((row) => Map<String, dynamic>.from(row))
              .toList();
          final row = pickHeldInboxItem(rows, turnId: current!.turnId ?? '');
          if (row != null) {
            activity = (row['activity'] ?? '').toString();
            final answer = (row['answer'] ?? '').toString();
            if (answer.isNotEmpty) _replaceReplyText(answer);
            if (row['partial'] != true && answer.isNotEmpty) {
              if (pool.api.ephemeral) {
                await NotificationCenter.instance.notifyTemporaryFinish(sessionId);
              } else {
                await NotificationCenter.instance.notifyPolledFinish(row, pool.api);
              }
              return true;
            }
          }
          final saved = repo.memory?.loadChats(repo.repo.fullName);
          final answer = replyAfterTurn(
              saved?.transcripts[sessionId] ?? [], current!.turnId ?? '');
          if (answer != null) {
            _taskCompleted |= answer.taskCompleted;
            _replaceReplyText(answer.content);
            return true;
          }
        } catch (_) {
          pollOk = false;
        }
        if (expired || stopped) break;
        pool.changed();
        _pollWait = Completer<void>();
        _pollTimer = Timer(const Duration(milliseconds: 400), _wakePoll);
        await _pollWait!.future;
      }
      return false;
    } finally {
      _holdTimeout?.cancel();
      _pollTimer?.cancel();
    }
  }
}
