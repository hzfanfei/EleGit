import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wenxiang/api/wenxiang_api.dart';
import 'package:wenxiang/models.dart';
import 'package:wenxiang/chat/running_sessions.dart';
import 'package:wenxiang/persist/app_memory.dart';
import 'package:wenxiang/screens/shell_page.dart';
import 'package:wenxiang/screens/chat_page.dart';
import 'package:wenxiang/theme.dart';
import 'package:wenxiang/utils/notification_center.dart';

import 'support/fake_api.dart';

ThemeData _theme() => wenxiangTheme().copyWith(splashFactory: NoSplash.splashFactory);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(RunningSessions.stopAllForTesting);

  // Chat's header has a repeating animation, so it never becomes settled.
  Future<void> pumpChat(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(ChatPage), findsOneWidget);
  }

  Future<AppMemory> memory() async {
    SharedPreferences.setMockInitialValues({});
    return AppMemory(await SharedPreferences.getInstance());
  }

  testWidgets('authorized shell opens repo list as home', (tester) async {
    final store = await memory();
    await store.saveGithubLogin('octo');

    await tester.pumpWidget(
      MaterialApp(
        theme: _theme(),
        home: ShellPage(api: FakeWenxiangApi(), memory: store),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('搜索仓库名'), findsOneWidget);
    expect(find.text('问象'), findsWidgets);
    expect(find.text('重新打开 GitHub'), findsNothing);
    expect(find.text('继续上次'), findsNothing);
  });

  testWidgets('last repo shortcut opens chat when present', (tester) async {
    final store = await memory();
    await store.saveLastRepo(sampleRepo());
    final api = FakeWenxiangApi();

    await tester.pumpWidget(
      MaterialApp(
        theme: _theme(),
        home: ShellPage(api: api, memory: store),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('继续上次'), findsOneWidget);
    expect(find.text('打开对话'), findsOneWidget);
    await tester.tap(find.byKey(const Key('wx-home-last')));
    await pumpChat(tester);
    expect(find.textContaining('从进度问起'), findsOneWidget);
  });

  testWidgets('repo tile opens chat with restored history', (tester) async {
    final store = await memory();
    await store.saveChats(
      'octo/demo',
      RepoChatStore(
        activeId: 's1',
        sessions: [
          ChatSession(
            id: 's1',
            title: '这个仓库最近在做什么？',
            createdAt: '2026-09-16T00:00:00Z',
            updatedAt: '2026-09-16T00:00:00Z',
            active: true,
          ),
        ],
        transcripts: {
          's1': [
            ChatMessage(role: 'user', content: '这个仓库最近在做什么？'),
            ChatMessage(role: 'assistant', content: '最近在修登录。', engine: 'local-progress'),
          ],
        },
      ),
    );
    final api = FakeWenxiangApi(
      checkoutStatusResult: CheckoutSyncStatus(
        present: true,
        upToDate: false,
        syncState: 'behind',
        behind: 2,
        path: '/home/fei/问象/octo/demo',
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: _theme(),
        home: ShellPage(api: api, memory: store),
      ),
    );
    await tester.pump();
    await tester.pump();

    await tester.tap(find.text('demo').first);
    await pumpChat(tester);

    expect(api.checkoutStatusFetchRemote, isFalse);
    expect(api.checkoutCalls, 0);
    expect(find.textContaining('最近在修登录'), findsOneWidget);
    expect(find.text('你问'), findsOneWidget);
  });

  testWidgets('settings preference applies immediately when reopening a repo',
      (tester) async {
    final store = await memory();
    await store.saveLastRepo(sampleRepo());
    final api = FakeWenxiangApi();
    await tester.pumpWidget(MaterialApp(
      theme: _theme(),
      home: ShellPage(api: api, memory: store),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('设置'));
    await tester.pumpAndSettle();
    final toggle = find.widgetWithText(SwitchListTile, '打开仓库时检查更新');
    await tester.scrollUntilVisible(toggle, 180);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(toggle).value, isFalse);

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    await store.prefs.reload();
    expect(store.syncRepoOnOpen(), isTrue);

    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('wx-home-last')));
    await pumpChat(tester);
    expect(api.checkoutStatusFetchRemote, isTrue);
    expect(api.checkoutCalls, 0);
  });

  testWidgets('service choice persists and keeps repo memory with its service',
      (tester) async {
    final store = await memory();
    await store.saveLastRepo(sampleRepo());
    final primary = FakeWenxiangApi();
    final secondary = _SecondaryApi();
    Widget app() => MaterialApp(
          theme: _theme(),
          home: ShellPage(api: primary, secondaryApi: secondary, memory: store),
        );
    addTearDown(() async {
      await NotificationCenter.instance.setEnabled(primary, want: false);
    });

    Future<void> choose(String label) async {
      await tester.tap(find.byTooltip('设置'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('连接服务'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ListTile, label).last);
      await tester.pumpAndSettle();
    }

    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    expect(find.text('继续上次'), findsOneWidget);
    await choose('第二套服务');
    expect(find.text('继续上次'), findsNothing);
    expect(store.prefs.getString('wx.connectedService'), 'secondary');
    expect(secondary.statusCalls, greaterThan(0));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    final previousCalls = secondary.statusCalls;
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    expect(secondary.statusCalls, greaterThan(previousCalls));
    expect(find.text('继续上次'), findsNothing);

    await choose('原服务');
    expect(find.text('继续上次'), findsOneWidget);
    expect(store.prefs.getString('wx.connectedService'), 'primary');
  });

  testWidgets('failed switch keeps the previous connection and can be retried',
      (tester) async {
    final store = await memory();
    final primary = FakeWenxiangApi();
    final secondary = _SecondaryApi()..available = false;
    await tester.pumpWidget(MaterialApp(
      theme: _theme(),
      home: ShellPage(api: primary, secondaryApi: secondary, memory: store),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('设置'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('连接服务'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('第二套服务'));
    await tester.pumpAndSettle();
    expect(find.textContaining('无法连接第二套服务'), findsOneWidget);
    expect(store.prefs.getString('wx.connectedService'), isNull);

    secondary.available = true;
    await tester.tap(find.text('第二套服务'));
    await tester.pumpAndSettle();
    expect(find.text('搜索仓库名'), findsOneWidget);
    expect(store.prefs.getString('wx.connectedService'), 'secondary');
  });

  testWidgets('an offline saved service can be changed on the startup screen',
      (tester) async {
    SharedPreferences.setMockInitialValues({'wx.connectedService': 'secondary'});
    final prefs = await SharedPreferences.getInstance();
    await tester.pumpWidget(MaterialApp(
      theme: _theme(),
      home: ShellPage(
        api: FakeWenxiangApi(),
        secondaryApi: _SecondaryApi()..available = false,
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('连接服务'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('原服务'));
    await tester.pumpAndSettle();
    expect(find.text('搜索仓库名'), findsOneWidget);
    expect(prefs.getString('wx.connectedService'), 'primary');
  });

  testWidgets('not logged in shows local repos on repo home', (tester) async {
    final store = await memory();
    await tester.pumpWidget(
      MaterialApp(
        theme: _theme(),
        home: ShellPage(
          api: FakeWenxiangApi(githubConnected: false),
          memory: store,
        ),
      ),
    );
    await tester.pump();
    await tester.pumpAndSettle();

    expect(find.text('demo'), findsOneWidget);
    expect(find.text('连接 GitHub'), findsNothing);
    await tester.tap(find.byTooltip('更多'));
    await tester.pumpAndSettle();
    expect(find.text('连接 GitHub'), findsOneWidget);
    expect(find.text('重新打开 GitHub'), findsNothing);
  });

  testWidgets('system and header back confirm before leaving chat', (tester) async {
    final store = await memory();
    final api = FakeWenxiangApi();

    await tester.pumpWidget(
      MaterialApp(
        theme: _theme(),
        home: ShellPage(api: api, memory: store),
      ),
    );
    await tester.pump();
    await tester.pump();

    await tester.tap(find.text('demo').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(find.textContaining('从进度问起'), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const Key('wx-leave-chat')), findsOneWidget);
    await tester.tap(find.byKey(const Key('wx-leave-chat-cancel')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('从进度问起'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const Key('wx-leave-chat-ok')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('搜索仓库名'), findsOneWidget);
    expect(find.textContaining('从进度问起'), findsNothing);

    await tester.tap(find.text('demo').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(find.byKey(const Key('wx-leave-chat')), findsNothing);
    await tester.tap(find.byTooltip('返回仓库'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const Key('wx-leave-chat')), findsOneWidget);
    await tester.tap(find.byKey(const Key('wx-leave-chat-ok')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const Key('wx-leave-chat')), findsNothing);
    expect(find.text('搜索仓库名'), findsOneWidget);
  });

  testWidgets('back on home does not leave the app', (tester) async {
    final store = await memory();
    await tester.pumpWidget(
      MaterialApp(
        theme: _theme(),
        home: ShellPage(api: FakeWenxiangApi(), memory: store),
      ),
    );
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.text('搜索仓库名'), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('搜索仓库名'), findsOneWidget);
    expect(find.byType(ShellPage), findsOneWidget);
  });

  testWidgets('edge swipes stay in chat and never exit from home', (tester) async {
    final store = await memory();
    await tester.pumpWidget(
      MaterialApp(
        theme: _theme(),
        home: ShellPage(api: FakeWenxiangApi(), memory: store),
      ),
    );
    await tester.pump();
    await tester.pumpAndSettle();

    await tester.tap(find.text('demo').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(find.textContaining('从进度问起'), findsOneWidget);

    final left = await tester.startGesture(const Offset(8, 360));
    await left.moveBy(const Offset(90, 0));
    await left.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(find.textContaining('从进度问起'), findsOneWidget);

    final size = tester.getSize(find.byType(ShellPage));
    final right = await tester.startGesture(Offset(size.width - 8, 360));
    await right.moveBy(const Offset(-90, 0));
    await right.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(find.textContaining('从进度问起'), findsOneWidget);

    await tester.tap(find.byTooltip('返回仓库'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const Key('wx-leave-chat-ok')));
    await tester.pumpAndSettle();
    expect(find.text('搜索仓库名'), findsOneWidget);

    final stay = await tester.startGesture(const Offset(8, 360));
    await stay.moveBy(const Offset(90, 0));
    await stay.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(find.byType(ShellPage), findsOneWidget);
    expect(find.text('搜索仓库名'), findsOneWidget);
  });
}

class _SecondaryApi extends FakeWenxiangApi {
  _SecondaryApi() : super(githubLogin: 'secondary');

  bool available = true;
  int statusCalls = 0;

  @override
  Future<ServerStatus> status() async {
    statusCalls++;
    if (!available) throw ApiException('Missing or invalid X-Wenxiang-Key');
    return super.status();
  }
}
