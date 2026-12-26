import 'dart:async' show unawaited;
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app_brand.dart';
import '../api/wenxiang_api.dart';
import '../chat/running_sessions.dart';
import '../config.dart';
import '../copy/errors.dart';
import '../diagnostics/client_error_log.dart';
import '../models.dart';
import '../persist/app_memory.dart';
import '../theme.dart';
import '../utils/background_sync.dart';
import '../utils/notification_center.dart';
import '../widgets/wx_chrome.dart';
import '../widgets/wx_motion.dart';
import 'book_reader_page.dart';
import 'books_page.dart';
import 'chat_page.dart';
import 'running_sessions_page.dart';
import 'repos_page.dart';
import 'settings_page.dart';
import 'static_files_page.dart';
import 'temporary_chat_page.dart';

enum AppStep { boot, repos, books, files, chat, bookRead, temporaryChat }

enum _Service {
  primary('原服务'),
  secondary('第二套服务');

  const _Service(this.label);
  final String label;

  static const preference = 'wx.connectedService';
}

typedef _ServiceChoice = ({_Service service, ServerStatus status});

class ShellPage extends StatefulWidget {
  const ShellPage({super.key, this.api, this.secondaryApi, this.memory});

  final WenxiangApi? api;
  final WenxiangApi? secondaryApi;
  final AppMemory? memory;

  @override
  State<ShellPage> createState() => ShellPageState();
}

class ShellPageState extends State<ShellPage> with WidgetsBindingObserver {
  AppStep _step = AppStep.boot;
  late final WenxiangApi _primary = widget.api ??
      WenxiangApi(
        baseUrl: AppEnv.publicUrl,
        apiKey: AppEnv.apiKey,
      );
  late final WenxiangApi _secondary = widget.secondaryApi ??
      WenxiangApi(
        baseUrl: AppEnv.secondaryPublicUrl,
        apiKey: AppEnv.secondaryApiKey,
      );
  _Service _service = _Service.primary;
  WenxiangApi get _api => _apiFor(_service);
  WenxiangApi _apiFor(_Service service) =>
      service == _Service.primary ? _primary : _secondary;

  bool _restoredService = false;
  AppMemory? _primaryMemory;
  AppMemory? _memory;
  RepoItem? _repo;
  BookItem? _book;
  bool _bookExpandAsk = false;
  RepoItem? _lastRepo;
  Object? _bootError;
  bool _booting = true;
  String _githubLogin = '';
  bool _githubConnected = false;
  bool _oauthAutoStart = false;
  var _reposKey = GlobalKey<ReposPageState>();
  bool _chatLeavePrompt = false;
  String? _requestedSessionId;

  bool _uploadingClientErrors = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _primaryMemory = _memory = widget.memory;
    _lastRepo = _memory?.lastRepo();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _boot();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_booting) return;
    if (state == AppLifecycleState.resumed) {
      unawaited(_refreshRoute());
      unawaited(_api.reportPresence('foreground'));
      _uploadClientErrors();
      if (NotificationCenter.instance.enabled.value) {
        unawaited(NotificationCenter.instance.fetchAndShowUnread());
      }
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      unawaited(_api.reportPresence('background'));
      if (NotificationCenter.instance.enabled.value) {
        unawaited(BackgroundSync.acquire(_api));
      }
      _uploadClientErrors();
    }
  }

  Future<void> _uploadClientErrors() async {
    if (_uploadingClientErrors) return;
    _uploadingClientErrors = true;
    final api = _api;
    try {
      for (var round = 0; round < 5; round += 1) {
        final batch = await ClientErrorLog.instance.peek(40, unsyncedOnly: true);
        if (batch.isEmpty || !identical(api, _api)) return;
        final accepted = await api.uploadClientLogs(
          batch,
          platform: Platform.operatingSystem,
        );
        if (accepted.isEmpty) return;
        await ClientErrorLog.instance.markSynced(accepted);
        final sent = batch.map((entry) => entry['id']?.toString()).toSet();
        if (!sent.every(accepted.toSet().contains)) return;
      }
    } catch (_) {
      // Keep the local file. A failed upload must not record another error.
    } finally {
      _uploadingClientErrors = false;
    }
  }

  Future<AppMemory?> _ensureMemory() async {
    final existing = _memory;
    if (existing != null) return existing;
    try {
      final primary = _primaryMemory ??=
          AppMemory(await SharedPreferences.getInstance());
      return _memory = _service == _Service.primary
          ? primary
          : AppMemory(primary.prefs, serviceUrl: _secondary.publicUrl);
    } catch (_) {
      return null;
    }
  }

  Future<ServerStatus> _connect(WenxiangApi api) async {
    if (api.apiKey.isEmpty) throw ApiException('请通过电脑 USB 重新配对问象。');
    await api.ping();
    return api.status();
  }

  Future<void> _boot({_ServiceChoice? choice}) async {
    setState(() {
      _booting = true;
      _bootError = null;
      _step = AppStep.boot;
      if (choice != null) {
        _service = choice.service;
        _memory = null;
        _lastRepo = null;
        _repo = null;
        _book = null;
        _requestedSessionId = null;
        _reposKey = GlobalKey<ReposPageState>();
      }
    });
    try {
      if (!_restoredService) {
        final prefs = (await _ensureMemory())?.prefs;
        if (prefs?.getString(_Service.preference) == _Service.secondary.name &&
            _secondary.apiKey.trim().isNotEmpty) {
          _service = _Service.secondary;
          _memory = null;
          _lastRepo = null;
        }
        _restoredService = true;
      }
      if (choice != null) await NotificationCenter.instance.resetService(_api);
      final memory = await _ensureMemory();
      if (!mounted) return;
      final api = _api;
      final status = choice?.status ?? await _connect(api);
      final before = api.baseUrl;
      await api.preferLan(status.lanUrls);
      if (!mounted) return;
      if (api.baseUrl != before && NotificationCenter.instance.enabled.value) {
        await NotificationCenter.instance.disconnect();
      }
      if (!mounted) return;
      setState(() {
        _booting = false;
        _githubConnected = status.githubConnected;
        _githubLogin = status.githubLogin.isNotEmpty
            ? status.githubLogin
            : (memory?.githubLogin() ?? '');
        _oauthAutoStart = false;
        _lastRepo = memory?.lastRepo() ?? _lastRepo;
        _step = AppStep.repos;
      });
      if (status.githubLogin.isNotEmpty) {
        await memory?.saveGithubLogin(status.githubLogin);
      }
      if (!mounted || !identical(api, _api)) return;
      unawaited(api.reportPresence('foreground'));
      if (NotificationCenter.instance.enabled.value) {
        // user opted in previously — restart the inbox socket now that api/key are known.
        unawaited(NotificationCenter.instance.setEnabled(
          api,
          want: true,
          memory: memory,
        ));
      }
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _booting = false;
        _bootError = humanizeError(err);
        _step = AppStep.boot;
      });
    } finally {
      if (mounted) unawaited(_uploadClientErrors());
    }
  }

  Future<void> _refreshRoute() async {
    final api = _api;
    final before = api.baseUrl;
    try {
      await api.preferLan(const []);
      final status = await api.status();
      await api.preferLan(status.lanUrls);
      if (!identical(api, _api)) return;
      if (api.baseUrl != before && NotificationCenter.instance.enabled.value) {
        await NotificationCenter.instance.disconnect();
        if (identical(api, _api)) {
          unawaited(NotificationCenter.instance.connect());
        }
      }
    } catch (_) {
      await api.preferLan(const []);
    }
    if (mounted) setState(() {});
  }

  Future<void> _onAuthorized() async {
    final api = _api;
    final memory = _memory;
    final status = await api.status();
    if (status.githubLogin.isNotEmpty) {
      await memory?.saveGithubLogin(status.githubLogin);
    }
    if (!mounted || !identical(api, _api)) return;
    setState(() {
      _githubConnected = status.githubConnected;
      _githubLogin = status.githubLogin;
      _oauthAutoStart = false;
    });
    _reposKey.currentState?.reload();
  }

  void _openRepo(RepoItem repo) {
    _requestedSessionId = null;
    _memory?.saveLastRepo(repo);
    _api.warmChatSession(repo.owner, repo.name).catchError((_) {});
    setState(() {
      _repo = repo;
      _step = AppStep.chat;
    });
  }

  void _openBooks() {
    setState(() => _step = AppStep.books);
  }

  Future<void> _openRunningSessions() async {
    final task = await Navigator.of(context).push<SessionExecution>(
      MaterialPageRoute(builder: (_) => RunningSessionsPage(running: RunningSessions.of(_api))),
    );
    if (!mounted || task == null) return;
    _memory?.saveLastRepo(task.repo.repo);
    setState(() {
      _repo = task.repo.repo;
      _requestedSessionId = task.sessionId;
      _step = AppStep.chat;
    });
  }

  void _openFiles() {
    setState(() => _step = AppStep.files);
  }

  Future<_ServiceChoice?> _chooseService(BuildContext context) {
    return showDialog<_ServiceChoice>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _ServiceDialog(
        current: _service,
        urlFor: (service) => _apiFor(service).publicUrl,
        activate: (service) async {
          final api = _apiFor(service);
          if (api.apiKey.trim().isEmpty) {
            throw ApiException('此安装包未配置${service.label}的连接密钥。');
          }
          await api.preferLan(const []);
          final status = await _connect(api);
          final prefs = await SharedPreferences.getInstance();
          try {
            if (!await prefs.setString(_Service.preference, service.name)) {
              throw ApiException('无法保存连接设置，请重试。');
            }
          } catch (_) {
            await prefs.reload();
            rethrow;
          }
          return (service: service, status: status);
        },
      ),
    );
  }

  Future<void> _openSettings() async {
    final choice = await Navigator.of(context).push(
      MaterialPageRoute<_ServiceChoice>(
        builder: (settingsContext) => SettingsPage(
          api: _api,
          memory: _memory,
          serviceLabel: _service.label,
          onSelectService: () async {
            final choice = await _chooseService(settingsContext);
            if (choice != null && settingsContext.mounted) {
              Navigator.of(settingsContext).pop(choice);
            }
          },
        ),
      ),
    );
    if (choice != null && mounted) await _boot(choice: choice);
  }

  Future<void> _chooseServiceFromBoot() async {
    final choice = await _chooseService(context);
    if (choice != null && mounted) await _boot(choice: choice);
  }

  void _backFromBooks() {
    setState(() => _step = AppStep.repos);
  }

  void _backFromFiles() {
    setState(() => _step = AppStep.repos);
  }

  Future<void> _openBookRead(BookItem book, {bool expandAsk = false}) async {
    if (_step != AppStep.books) return;
    setState(() {
      _book = book;
      _bookExpandAsk = expandAsk;
      _step = AppStep.bookRead;
    });
  }

  void _backFromBookRead() {
    setState(() {
      _step = AppStep.books;
      _book = null;
      _bookExpandAsk = false;
    });
  }

  void _backFromChat() {
    setState(() {
      _step = AppStep.repos;
      _lastRepo = _memory?.lastRepo();
    });
  }

  Future<void> _confirmLeaveChat() async {
    if (_chatLeavePrompt || !mounted || _step != AppStep.chat) return;
    _chatLeavePrompt = true;
    try {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          key: const Key('wx-leave-chat'),
          title: const Text('离开这个对话？'),
          content: const Text('确认后回到仓库列表。'),
          actions: [
            TextButton(
              key: const Key('wx-leave-chat-cancel'),
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('wx-leave-chat-ok'),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('离开'),
            ),
          ],
        ),
      );
      if (ok == true && mounted && _step == AppStep.chat) _backFromChat();
    } finally {
      _chatLeavePrompt = false;
    }
  }

  bool _handlePop() {
    if (_step == AppStep.temporaryChat) {
      setState(() => _step = AppStep.repos);
      return true;
    }
    if (_step == AppStep.bookRead) {
      _backFromBookRead();
      return true;
    }
    if (_step == AppStep.books) {
      _backFromBooks();
      return true;
    }
    if (_step == AppStep.files) {
      _backFromFiles();
      return true;
    }
    if (_step == AppStep.chat) {
      unawaited(_confirmLeaveChat());
      return true;
    }
    if (_step == AppStep.repos) {
      if (_reposKey.currentState?.consumeBack() == true) return true;
    }
    return false;
  }

  Widget _fit(Widget child) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = MediaQuery.sizeOf(context);
        return SizedBox(
          width: constraints.maxWidth.isFinite ? constraints.maxWidth : size.width,
          height: constraints.maxHeight.isFinite ? constraints.maxHeight : size.height,
          child: child,
        );
      },
    );
  }

  List<Page<void>> _pages() {
    if (_step == AppStep.boot) {
      return [
        MaterialPage<void>(
          key: const ValueKey('boot'),
          name: 'boot',
          child: _fit(_BootPane(
            busy: _booting,
            error: _bootError,
            onRetry: _boot,
            onSelectService: _chooseServiceFromBoot,
          )),
        ),
      ];
    }
    return [
      MaterialPage<void>(
        key: ValueKey('repos-${_service.name}-$_githubConnected-$_githubLogin'),
        name: 'repos',
        child: _fit(ReposPage(
          key: _reposKey,
          api: _api,
          memory: _memory,
          githubConnected: _githubConnected,
          githubLogin: _githubLogin,
          autoStartOAuth: _oauthAutoStart,
          lastRepo: _lastRepo,
          onAuthorized: _onAuthorized,
          onOpen: _openRepo,
          onOpenBooks: _openBooks,
          onOpenFiles: _openFiles,
          onOpenSettings: _openSettings,
          onOpenRunningSessions: _openRunningSessions,
          onOpenTemporaryChat: () => setState(() => _step = AppStep.temporaryChat),
        )),
      ),
      if (_step == AppStep.temporaryChat)
        WxFadePage<void>(
          key: const ValueKey('temporary-chat'),
          name: 'temporaryChat',
          child: _fit(TemporaryChatPage(
            api: _api,
            onBack: () => setState(() => _step = AppStep.repos),
          )),
        ),
      if (_step == AppStep.files)
        WxFadePage<void>(
          key: const ValueKey('files'),
          name: 'files',
          child: _fit(StaticFilesPage(
            api: _api,
            onBack: _backFromFiles,
          )),
        ),
      if (_step == AppStep.books)
        WxFadePage<void>(
          key: const ValueKey('books'),
          name: 'books',
          child: _fit(BooksPage(
            api: _api,
            onBack: _backFromBooks,
            onRead: _openBookRead,
            prefs: _memory?.prefs,
            keyPrefix: _memory?.keyPrefix ?? '',
          )),
        ),
      if (_step == AppStep.bookRead && _book != null)
        WxFadePage<void>(
          key: ValueKey('book-read-${_book!.id}'),
          name: 'bookRead',
          child: _fit(BookReaderPage(
            api: _api,
            book: _book!,
            expandAsk: _bookExpandAsk,
            prefs: _memory?.prefs,
            memory: _memory,
            onBack: _backFromBookRead,
          )),
        ),
      if (_step == AppStep.chat && _repo != null)
        WxFadePage<void>(
          key: ValueKey('chat-${_repo!.fullName}'),
          name: 'chat',
          child: _fit(ChatPage(
            api: _api,
            repo: _repo!,
            memory: _memory,
            initialSessionId: _requestedSessionId,
            onBack: _confirmLeaveChat,
          )),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        _handlePop();
      },
      child: SizedBox.expand(
        child: Navigator(
            pages: _pages(),
            onDidRemovePage: (page) {
              final name = page.name;
              if (name == 'bookRead' && _step == AppStep.bookRead) {
                _backFromBookRead();
              } else if (name == 'books' && _step == AppStep.books) {
                _backFromBooks();
              } else if (name == 'files' && _step == AppStep.files) {
                _backFromFiles();
              } else if (name == 'chat' && _step == AppStep.chat) {
                _backFromChat();
              } else if (name == 'temporaryChat' && _step == AppStep.temporaryChat) {
                setState(() => _step = AppStep.repos);
              }
            },
          ),
        ),
    );
  }
}

class _ServiceDialog extends StatefulWidget {
  const _ServiceDialog({
    required this.current,
    required this.urlFor,
    required this.activate,
  });

  final _Service current;
  final String Function(_Service) urlFor;
  final Future<_ServiceChoice> Function(_Service) activate;

  @override
  State<_ServiceDialog> createState() => _ServiceDialogState();
}

class _ServiceDialogState extends State<_ServiceDialog> {
  _Service? _pending;
  String? _error;

  Future<void> _select(_Service service) async {
    if (_pending != null) return;
    setState(() {
      _pending = service;
      _error = null;
    });
    try {
      final choice = await widget.activate(service);
      if (mounted) Navigator.of(context).pop(choice);
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _pending = null;
        final message = err is ApiException && err.message.contains('X-Wenxiang-Key')
            ? '请检查此安装包的连接密钥。'
            : humanizeError(err);
        _error = '无法连接${service.label}。$message';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: _pending == null,
      child: AlertDialog(
        scrollable: true,
        title: const Text('连接服务'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final service in _Service.values)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(service.label),
                subtitle: Text(widget.urlFor(service)),
                selected: service == widget.current,
                trailing: _pending == service
                    ? const WxLoading(size: 20)
                    : service == widget.current
                        ? const Icon(Icons.check)
                        : null,
                onTap: _pending == null && service != widget.current
                    ? () => _select(service)
                    : null,
              ),
            if (_error != null)
              Text(_error!, style: const TextStyle(color: Wx.danger)),
          ],
        ),
        actions: [
          TextButton(
            onPressed: _pending == null ? () => Navigator.of(context).pop() : null,
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }
}

class _BootPane extends StatelessWidget {
  const _BootPane({
    required this.busy,
    required this.error,
    required this.onRetry,
    required this.onSelectService,
  });

  final bool busy;
  final Object? error;
  final VoidCallback onRetry;
  final VoidCallback onSelectService;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: Wx.pagePadding,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 400),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  busy ? const WxLoading(size: 44) : const WxMark(size: 44),
                  const SizedBox(height: 22),
                  Text(AppBrand.label, style: Theme.of(context).textTheme.displaySmall),
                  if (AppBrand.isBackup) ...[
                    const SizedBox(height: 8),
                    Chip(
                      label: const Text('备用安装'),
                      visualDensity: VisualDensity.compact,
                      backgroundColor: Wx.accent.withValues(alpha: 0.22),
                      side: BorderSide(color: Wx.accent.withValues(alpha: 0.55)),
                    ),
                  ],
                  const SizedBox(height: 10),
                  Text(
                    busy
                        ? '正在连接本机服务'
                        : (error == null ? '打开即问本机仓库进度。' : ''),
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                  if (error != null && !busy) ...[
                    const SizedBox(height: 28),
                    WxErrorPanel(error: error!, onRetry: onRetry),
                    TextButton(
                      onPressed: onSelectService,
                      child: const Text('连接服务'),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
