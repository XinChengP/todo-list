import 'dart:async';
import 'dart:convert';
import 'dart:io' show exit;

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:home_widget/home_widget.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import '../db/database.dart' show Task;
import '../plugins/plugin_api.dart';
import '../plugins/webhook_plugin.dart';
import '../providers.dart';
import '../reminders.dart';
import '../repo/quick_add.dart';
import '../repo/task_filters.dart';
import '../repo/task_repository.dart';
import '../widget_bridge.dart';
import '../win32_float_window.dart';
import 'edit_task_dialog.dart';
import 'format.dart' show dueLabel;
import 'help_dialog.dart';
import 'manage_lists_dialog.dart';
import 'settings_dialog.dart';
import 'task_tile.dart';

class HomePage extends ConsumerStatefulWidget {
  const HomePage({super.key, this.startInTray = false});

  /// 开机自启模式：主窗口已隐藏，启动后直接拉起悬浮窗
  final bool startInTray;

  @override
  ConsumerState<HomePage> createState() => _HomePageState();
}

class _HomePageState extends ConsumerState<HomePage>
    with WindowListener, TrayListener, WidgetsBindingObserver {
  /// 与 MainActivity 通信：消费掉卡片启动 Intent，避免重复执行
  static const _intentChannel = MethodChannel('todo/widget_intent');

  WindowController? _floatController;
  Timer? _floatNotifyDebounce;
  StreamSubscription<Uri?>? _widgetClickSub;
  DateTime? _lastResumeSync;
  bool _searching = false;
  bool _floatVisible = false; // 悬浮窗当前是否可见（含被它自己的 ✕ 关闭的情况）
  final _searchController = TextEditingController();

  bool get _isWindows =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;
  bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  void initState() {
    super.initState();
    // 启动自动同步一次（未配置则静默跳过）
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // 启动同步：5 分钟内已有同步就跳过，避免频繁热重启堆积请求
      final now = DateTime.now();
      final last = _lastResumeSync;
      if (last == null || now.difference(last) > const Duration(minutes: 5)) {
        _lastResumeSync = now;
        ref.read(syncControllerProvider.notifier).run(auto: true);
      }
      // 桌面卡片勾选的周期任务只写了 completed_at，这里补推进到下一次
      _reconcileRecurring();
      // 读取手动排序开关（本地设置）
      ref.read(taskRepoProvider).isManualSort().then((on) {
        if (mounted) ref.read(manualSortProvider.notifier).state = on;
      });
      // 插件宿主：注册内置 Webhook 插件并订阅任务事件（幂等）
      PluginHost.register(WebhookPlugin(ref.read(databaseProvider)));
      unawaited(PluginHost.init(ref.read(taskRepoProvider)));
    });
    if (_isAndroid) {
      WidgetsBinding.instance.addObserver(this);
      _lastResumeSync = DateTime.now(); // 启动同步已在上面触发，首次 resume 不重复
      // 圆点在桌面直接写库，原生需要知道 drift 库文件路径
      WidgetBridge.ensureDbPath();
      // 桌面卡片：旧版卡片点击会带 toggle 深链接进来（兼容兜底，新版走广播）
      () async {
        try {
          final initial = await HomeWidget.initiallyLaunchedFromHomeWidget();
          if (initial != null) {
            _handleWidgetUri(initial);
            // 同一个启动 Intent 只消费一次（进程被系统重建时不会把状态翻回去）
            await _intentChannel.invokeMethod<void>('consumeInitialIntent');
          }
        } catch (_) {}
        _widgetClickSub = HomeWidget.widgetClicked.listen(_handleWidgetUri);
      }();
    }
    if (_isWindows) {
      // ✕/主界面返回 → 隐藏到托盘（进程常驻，悬浮窗不受影响）
      unawaited(windowManager.setPreventClose(true));
      TrayManager.instance.addListener(this);
      _initTray();
      // 开机自启：主窗口留在托盘，直接把悬浮窗摆出来
      if (widget.startInTray) {
        WidgetsBinding.instance.addPostFrameCallback((_) async {
          if (!mounted) return;
          // 必须等首帧之后再藏：Flutter 的 Windows runner 会在首帧显示窗口，
          // 在 waitUntilReadyToShow 回调里 hide 会被它覆盖（实测主窗口又出现了）。
          // windowManager.hide() 在没 show 过时句柄可能没缓存 → 用 Win32 直接藏。
          try {
            await windowManager.hide();
          } catch (_) {}
          Win32FloatWindow.hideMainWindow();
          if (mounted) await _toggleFloatWindow();
          // runner 可能在首帧之后才真正 show 主窗口，补两次重藏（幂等）
          for (final ms in const [300, 1200]) {
            Timer(Duration(milliseconds: ms), () {
              if (mounted) Win32FloatWindow.hideMainWindow();
            });
          }
        });
      }
      // 悬浮窗勾选任务后通知主窗口刷新
      () async {
        try {
          final me = await WindowController.fromCurrentEngine();
          await me.setWindowMethodHandler((call) async {
            if (call.method == 'refresh') {
              ref.invalidate(allTasksProvider);
            } else if (call.method == 'floatHidden') {
              // 悬浮窗点 ✕ 后告知主窗口，顶栏开关状态要同步
              if (mounted) setState(() => _floatVisible = false);
            }
            return null;
          });
        } catch (_) {
          // 桌面多窗口不可用时静默跳过
        }
      }();
      // 主窗口重新聚焦时强制刷新（悬浮窗可能改过数据库）
      windowManager.addListener(this);
    }
  }

  /// 桌面卡片圆点点击：切换该任务完成状态并静默同步
  void _handleWidgetUri(Uri? uri) {
    if (uri == null || uri.host != 'widget-toggle') return;
    final id = uri.queryParameters['id'];
    if (id == null || id.isEmpty) return;
    () async {
      try {
        final t = await ref.read(databaseProvider).getTaskById(id);
        if (t == null || t.deletedAt != null) return;
        await ref
            .read(taskRepoProvider)
            .setCompleted(t, done: t.completedAt == null);
        ref.invalidate(allTasksProvider);
        // 不在这里立刻请求：写库产生的 dirty 会由下一次自动同步合并上传，
        // 避免频繁点卡片时一次点一个请求（Cloudflare 请求数放大）
      } catch (_) {}
    }();
  }

  // ---- 托盘（Windows）：✕ 最小化到托盘，托盘菜单控制 ----
  Future<void> _initTray() async {
    try {
      await TrayManager.instance.setIcon('assets/icon/tray_icon.ico');
      await TrayManager.instance.setToolTip('任务清单');
      final menu = Menu(items: [
        MenuItem(label: '显示主窗口', onClick: (menuItem) => _showMainWindow()),
        MenuItem(label: '显示/隐藏悬浮窗', onClick: (menuItem) => _toggleFloatWindow()),
        MenuItem.separator(),
        MenuItem(label: '退出', onClick: (menuItem) => _exitApp()),
      ]);
      await TrayManager.instance.setContextMenu(menu);
    } catch (_) {}
  }

  Future<void> _showMainWindow() async {
    await windowManager.show();
    await windowManager.focus();
  }

  /// 托盘「退出」：结束进程（悬浮窗随进程一并关闭）
  void _exitApp() {
    TrayManager.instance.removeListener(this);
    exit(0);
  }

  @override
  void onWindowClose() {
    // ✕ → 隐藏到托盘而不是退出（悬浮窗因此持续可用）
    windowManager.hide();
  }

  @override
  void onTrayIconMouseDown() {
    _showMainWindow();
  }

  @override
  void onTrayIconRightMouseDown() {
    // Windows 原生不自动弹菜单，需手动触发
    TrayManager.instance.popUpContextMenu();
  }

  @override
  void dispose() {
    if (_isAndroid) WidgetsBinding.instance.removeObserver(this);
    if (_isWindows) {
      TrayManager.instance.removeListener(this);
      _floatNotifyDebounce?.cancel();
      windowManager.removeListener(this);
      () async {
        try {
          final me = await WindowController.fromCurrentEngine();
          await me.setWindowMethodHandler(null); // 注销跨窗口 handler，释放闭包引用
        } catch (_) {}
      }();
    }
    _widgetClickSub?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  @override
  void onWindowFocus() {
    ref.invalidate(allTasksProvider);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    // 桌面圆点是在原生侧直接改库的，App 的查询流收不到通知：
    // 回到前台时重新查询一次，避免列表显示旧状态
    ref.invalidate(allTasksProvider);
    // 桌面卡片勾选的周期任务只写了 completed_at，回前台时补推进
    _reconcileRecurring();
    // 顺带补一次同步（5 分钟内只触发一次，避免频繁切 App 造成无谓请求）
    final now = DateTime.now();
    final last = _lastResumeSync;
    if (last == null || now.difference(last) > const Duration(minutes: 5)) {
      _lastResumeSync = now;
      ref.read(syncControllerProvider.notifier).run(auto: true);
    }
  }

  /// 周期任务补推进：原生接收器算不了"下一次"，由 App 侧统一处理。
  Future<void> _reconcileRecurring() async {
    try {
      final n = await ref.read(taskRepoProvider).reconcileRecurring();
      if (n > 0) ref.invalidate(allTasksProvider);
    } catch (_) {}
  }

  /// 勾选任务。周期任务完成后会滚到下一次，这里弹一条提示（新日期立刻可见）。
  Future<void> _toggle(TaskRepository repo, Task t, bool done) async {
    final r = await repo.setCompleted(t, done: done);
    if (!mounted || !done) return;
    final next = r.nextDue;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(next != null
            ? '已完成「${t.title}」，下次 ${dueLabel(next)}'
            : (r.ended
                ? '已完成「${t.title}」（周期结束）'
                : '已完成「${t.title}」')),
        duration: const Duration(seconds: 3),
        action: SnackBarAction(
          label: '撤销',
          onPressed: () => repo.undoCompletion(t, r),
        ),
      ),
    );
  }

  /// 切换搜索栏：关闭时清空关键字，避免"看不见但还在过滤"
  void _toggleSearch() {
    setState(() => _searching = !_searching);
    if (!_searching) {
      _searchController.clear();
      ref.read(searchQueryProvider.notifier).state = '';
    }
  }

  /// 快捷筛选 bottom sheet（可多选，与状态/清单/搜索叠加）
  Future<void> _openQuickFilter() async {
    final applied = await showModalBottomSheet<Set<QuickFilter>>(
      context: context,
      showDragHandle: true,
      builder: (ctx) {
        var picked = {...ref.read(quickFiltersProvider)};
        return StatefulBuilder(
          builder: (ctx, setSheetState) => Padding(
            padding: EdgeInsets.fromLTRB(
                16, 0, 16, 16 + MediaQuery.paddingOf(ctx).bottom),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('筛选', style: Theme.of(ctx).textTheme.titleMedium),
                const SizedBox(height: 4),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  value: ref.read(manualSortProvider),
                  title: const Text('手动排序（拖拽调整顺序）'),
                  subtitle: const Text('顺序会同步到其它设备'),
                  onChanged: (on) async {
                    await ref.read(taskRepoProvider).setManualSort(on);
                    ref.read(manualSortProvider.notifier).state = on;
                    if (on) {
                      // 用当前可视顺序播种 sort_order，拖拽立刻可用
                      final rows = ref.read(tasksProvider).valueOrNull ?? const [];
                      await ref.read(taskRepoProvider).reorder([for (final t in rows) t.id]);
                    }
                    if (ctx.mounted) Navigator.pop(ctx, null);
                  },
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    for (final f in QuickFilter.values)
                      FilterChip(
                        label: Text(quickFilterLabel(f)),
                        selected: picked.contains(f),
                        onSelected: (on) => setSheetState(() {
                          if (on) {
                            picked.add(f);
                          } else {
                            picked.remove(f);
                          }
                        }),
                      ),
                  ],
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    TextButton(
                      onPressed: () => setSheetState(() => picked = {}),
                      child: const Text('清除全部'),
                    ),
                    const Spacer(),
                    FilledButton(
                      onPressed: () => Navigator.pop(ctx, picked),
                      child: const Text('应用'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
    if (applied != null) {
      ref.read(quickFiltersProvider.notifier).state = applied;
    }
  }

  /// 任务变化后主动通知悬浮窗刷新（防抖：一批变化只通知一次）。
  /// 悬浮窗自身有数据签名去重，重复通知无害。
  void _notifyFloatRefresh() {
    if (!_isWindows || _floatController == null) return;
    _floatNotifyDebounce?.cancel();
    _floatNotifyDebounce = Timer(const Duration(milliseconds: 800), () async {
      try {
        await _floatController?.invokeMethod('refresh');
      } catch (_) {
        _floatController = null; // 悬浮窗已销毁，下次重建
      }
    });
  }

  /// 打开/聚焦悬浮窗。数据库绝对路径随窗口参数传入
  /// （子引擎不注册任何 Flutter 插件，必须避免它自己解析路径）。
  /// 显示/隐藏悬浮窗（顶栏按钮与托盘菜单共用）。
  /// 数据库绝对路径随窗口参数传入（子引擎不注册任何 Flutter 插件，
  /// 必须避免它自己解析路径）。
  Future<void> _toggleFloatWindow() async {
    if (_floatController == null) {
      final docs = await getApplicationDocumentsDirectory();
      final dbPath = p.join(docs.path, 'todo_app.sqlite');
      final controller = await WindowController.create(
        WindowConfiguration(
          arguments: jsonEncode({'entry': 'float_window', 'db': dbPath}),
        ),
      );
      _floatController = controller;
      await controller.show();
      _floatVisible = true;
    } else if (_floatVisible) {
      try {
        await _floatController!.invokeMethod('hide');
        _floatVisible = false;
      } catch (_) {
        _floatController = null; // 悬浮窗已被销毁，下次重建
        _floatVisible = false;
      }
    } else {
      try {
        await _floatController!.invokeMethod('show');
        _floatVisible = true;
      } catch (_) {
        _floatController = null; // 悬浮窗已被销毁，下次重建
        _floatVisible = false;
      }
    }
    if (mounted) setState(() {}); // 刷新顶栏图标状态
  }

  Widget _tile(TaskRepository repo, Task t, TaskFilter filter,
      Map<String, String> listNames, int streak, bool manual, int? index) {
    return TaskTile(
      key: ValueKey(t.id),
      task: t,
      listName: filter == TaskFilter.all ? listNames[t.listId] : null,
      streak: streak,
      dragIndex: manual ? index : null,
      onToggle: (done) => _toggle(repo, t, done),
      onDelete: () => _deleteWithUndo(repo, t),
      onTap: () => showEditTaskDialog(context, ref, t),
    );
  }

  /// 拖拽排序：按可视顺序重写 sort_order（事务内、只写变化的行）
  Future<void> _onReorder(
      TaskRepository repo, List<Task> visible, int oldIndex, int newIndex) async {
    if (newIndex > oldIndex) newIndex -= 1;
    final ids = [for (final t in visible) t.id];
    if (oldIndex < 0 || oldIndex >= ids.length) return;
    final moved = ids.removeAt(oldIndex);
    ids.insert(newIndex.clamp(0, ids.length), moved);
    await repo.reorder(ids);
  }

  /// 删除（软删除）+ 撤销入口
  Future<void> _deleteWithUndo(TaskRepository repo, Task t) async {
    await repo.delete(t);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已删除「${t.title}」'),
        behavior: SnackBarBehavior.floating,
        action: SnackBarAction(
          label: '撤销',
          onPressed: () => repo.restore(t),
        ),
      ),
    );
  }

  Future<void> _manualSync() async {
    final ok = await ref.read(syncControllerProvider.notifier).run();
    if (!ok && mounted) {
      final msg = ref.read(syncControllerProvider).message;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(msg ?? '同步失败'), width: 420),
      );
    }
  }

  Future<void> _openSettings() async {
    final saved = await showSettingsDialog(context, ref);
    if (saved && mounted) await _manualSync();
  }

  @override
  Widget build(BuildContext context) {
    final filter = ref.watch(taskFilterProvider);
    final tasksAsync = ref.watch(tasksProvider);
    final repo = ref.watch(taskRepoProvider);
    final showCompleted = ref.watch(showCompletedProvider);
    final manualSort = ref.watch(manualSortProvider);
    final streaks = ref.watch(streakProvider);
    // "全部"视图下给每行标出所属清单（清单页内再标就重复了）
    final listNames = <String, String>{
      for (final l in ref.watch(allListsProvider).valueOrNull ?? const [])
        l.id: l.name,
    };

    // 任务变化 → 更新荣耀桌面卡片快照 + 通知悬浮窗刷新
    ref.listen(activeTasksProvider, (_, next) {
      next.whenData((tasks) {
        WidgetBridge.update(tasks);
        _notifyFloatRefresh();
        // 有提醒任务时确保通知权限（每次启动最多问一次），再重排
        ReminderService.ensureStartupPermissions(tasks);
        ReminderService.schedule(tasks);
      });
    });

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        // 主页一级返回：直接结束应用回桌面（一步到位）
        if (!didPop) SystemNavigator.pop();
      },
      child: Scaffold(
      resizeToAvoidBottomInset: false, // 避让交给 QuickAddBar 手动处理（ROM 兼容）
      appBar: AppBar(
        automaticallyImplyLeading: false, // 隐藏误导性的返回箭头
        title: const Text('任务清单'),
        actions: [
          IconButton(
            onPressed: _toggleSearch,
            tooltip: _searching ? '关闭搜索' : '搜索',
            icon: Icon(_searching ? Icons.search_off : Icons.search),
          ),
          // 快捷筛选用角标显示生效条件数
          Consumer(
            builder: (context, ref, _) {
              final n = ref.watch(quickFiltersProvider).length;
              return IconButton(
                onPressed: _openQuickFilter,
                tooltip: '筛选${n > 0 ? '（$n 项生效）' : ''}',
                icon: Badge(
                  isLabelVisible: n > 0,
                  label: Text('$n'),
                  child: Icon(n > 0 ? Icons.filter_alt : Icons.filter_alt_outlined),
                ),
              );
            },
          ),
          // 隐藏已完成（状态开关：隐藏时用实心图标表示"过滤生效"）
          IconButton(
            onPressed: () =>
                ref.read(showCompletedProvider.notifier).state = !showCompleted,
            tooltip: showCompleted ? '隐藏已完成' : '显示已完成',
            icon: Icon(
              showCompleted ? Icons.visibility_outlined : Icons.visibility_off,
            ),
          ),
          if (_isWindows)
            IconButton(
              onPressed: _toggleFloatWindow,
              tooltip: _floatVisible ? '隐藏悬浮窗' : '显示悬浮窗',
              isSelected: _floatVisible,
              icon: const Icon(Icons.picture_in_picture_alt_outlined),
              selectedIcon: const Icon(Icons.picture_in_picture),
            ),
          // 同步状态只在按钮内部订阅：一次同步会切换 syncing→success 两次状态，
          // 挂在 build 顶层会让整张任务列表跟着重建两遍
          Consumer(
            builder: (context, ref, _) {
              final syncState = ref.watch(syncControllerProvider);
              return IconButton(
                onPressed: syncState.phase == SyncPhase.syncing ? null : _manualSync,
                tooltip: switch (syncState.phase) {
                  SyncPhase.syncing => '同步中…',
                  SyncPhase.success => '已同步（点此再次同步）',
                  SyncPhase.error => '同步失败：${syncState.message ?? ''}',
                  SyncPhase.authError => syncState.message ?? '未配置同步',
                  SyncPhase.idle => '同步',
                },
                icon: switch (syncState.phase) {
                  SyncPhase.syncing => const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2)),
                  SyncPhase.success => const Icon(Icons.cloud_done_outlined),
                  SyncPhase.error => Icon(Icons.cloud_off,
                      color: Theme.of(context).colorScheme.error),
                  SyncPhase.authError => const Icon(Icons.cloud_off_outlined),
                  SyncPhase.idle => const Icon(Icons.sync),
                },
              );
            },
          ),
          IconButton(
            onPressed: () => showHelpDialog(context),
            tooltip: '使用说明',
            icon: const Icon(Icons.help_outline),
          ),
          IconButton(
            onPressed: _openSettings,
            tooltip: '同步设置',
            icon: const Icon(Icons.settings_outlined),
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: Column(
        children: [
          if (_searching)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: TextField(
                controller: _searchController,
                autofocus: true,
                decoration: InputDecoration(
                  isDense: true,
                  hintText: '搜索标题或备注',
                  prefixIcon: const Icon(Icons.search, size: 20),
                  suffixIcon: IconButton(
                    icon: const Icon(Icons.clear, size: 20),
                    tooltip: '清空',
                    onPressed: () {
                      _searchController.clear();
                      ref.read(searchQueryProvider.notifier).state = '';
                    },
                  ),
                  border: const OutlineInputBorder(),
                ),
                onChanged: (v) =>
                    ref.read(searchQueryProvider.notifier).state = v,
              ),
            ),
          const QuickAddBar(),
          const ListChipsRow(),
          Expanded(
            child: tasksAsync.when(
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (e, _) => Center(child: Text('加载失败：$e')),
              data: (tasks) => tasks.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(32),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              _searching ||
                                      ref.read(quickFiltersProvider).isNotEmpty
                                  ? Icons.search_off
                                  : Icons.task_alt,
                              size: 56,
                              color: Theme.of(context)
                                  .colorScheme
                                  .outlineVariant,
                            ),
                            const SizedBox(height: 14),
                            Text(
                              _searching ||
                                      ref.read(quickFiltersProvider).isNotEmpty
                                  ? '没有符合条件的任务'
                                  : '还没有待办',
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                            const SizedBox(height: 6),
                            Text(
                              _searching ||
                                      ref.read(quickFiltersProvider).isNotEmpty
                                  ? '试试放宽筛选条件，或清空搜索'
                                  : '在顶部输入框加一个，支持「明天18点 !高 #家务 每周」',
                              textAlign: TextAlign.center,
                              style: Theme.of(context)
                                  .textTheme
                                  .bodySmall
                                  ?.copyWith(
                                    color: Theme.of(context)
                                        .colorScheme
                                        .outline,
                                  ),
                            ),
                          ],
                        ),
                      ),
                    )
                  : (manualSort
                      ? ReorderableListView.builder(
                          padding: const EdgeInsets.only(bottom: 24),
                          buildDefaultDragHandles: false,
                          itemCount: tasks.length,
                          onReorder: (oldIndex, newIndex) =>
                              _onReorder(repo, tasks, oldIndex, newIndex),
                          itemBuilder: (_, i) {
                            final t = tasks[i];
                            return _tile(repo, t, filter, listNames,
                                streaks[t.id] ?? 0, manualSort, i);
                          },
                        )
                      : ListView.builder(
                          padding: const EdgeInsets.only(bottom: 24),
                          itemCount: tasks.length,
                          itemBuilder: (_, i) {
                            final t = tasks[i];
                            return _tile(repo, t, filter, listNames,
                                streaks[t.id] ?? 0, manualSort, null);
                          },
                        )),
            ),
          ),
        ],
      ),
      // 放在 bottomNavigationBar 而不是 body 末尾：
      // SnackBar 会浮在它上方，不会挡住筛选按钮（删除撤销/完成提示都被挡过）
      bottomNavigationBar: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
          child: SegmentedButton<TaskFilter>(
            showSelectedIcon: false,
            segments: const [
              ButtonSegment(value: TaskFilter.all, label: Text('全部')),
              ButtonSegment(value: TaskFilter.active, label: Text('进行中')),
              ButtonSegment(value: TaskFilter.done, label: Text('已完成')),
            ],
            selected: {filter},
            onSelectionChanged: (s) =>
                ref.read(taskFilterProvider.notifier).state = s.first,
          ),
        ),
      ),
      ),
    );
  }
}

/// 清单横向选择条：全部 / 各清单（带未完成角标）/ 管理入口
class ListChipsRow extends ConsumerWidget {
  const ListChipsRow({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final listsAsync = ref.watch(allListsProvider);
    final selected = ref.watch(listFilterProvider);
    final counts = ref.watch(
      allTasksProvider.select((v) => activeCountByList(v.valueOrNull ?? const [])),
    );

    return SizedBox(
      height: 44,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
            child: ChoiceChip(
              label: const Text('全部'),
              selected: selected == null,
              showCheckmark: false,
              onSelected: (_) =>
                  ref.read(listFilterProvider.notifier).state = null,
            ),
          ),
          ...listsAsync.maybeWhen(
            data: (lists) => [
              for (final l in lists)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                  child: ChoiceChip(
                    label: Text(
                      (counts[l.id] ?? 0) > 0
                          ? '${l.name} · ${counts[l.id]}'
                          : l.name,
                    ),
                    showCheckmark: false,
                    selected: selected == l.id,
                    onSelected: (on) => ref
                        .read(listFilterProvider.notifier)
                        .state = on ? l.id : null,
                  ),
                ),
            ],
            orElse: () => const <Widget>[],
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
            child: ActionChip(
              avatar: const Icon(Icons.add, size: 16),
              label: const Text('清单'),
              onPressed: () => showManageListsDialog(context, ref),
            ),
          ),
        ],
      ),
    );
  }
}

/// 底部快速添加栏：支持快捷语法
///   `买牛奶 明天18点 !高 #家务 每周`
class QuickAddBar extends ConsumerStatefulWidget {
  const QuickAddBar({super.key});

  @override
  ConsumerState<QuickAddBar> createState() => _QuickAddBarState();
}

class _QuickAddBarState extends ConsumerState<QuickAddBar> {
  final _controller = TextEditingController();
  QuickAddResult _parsed = const QuickAddResult(title: '');

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _onChanged(String text) {
    final next = parseQuickAdd(text);
    if (next.title != _parsed.title ||
        next.dueAt != _parsed.dueAt ||
        next.priority != _parsed.priority ||
        next.listName != _parsed.listName ||
        next.repeat?.encode() != _parsed.repeat?.encode()) {
      setState(() => _parsed = next);
    }
  }

  Future<void> _submit() async {
    final text = _controller.text.trim();
    if (text.isEmpty) return;
    final parsed = parseQuickAdd(text);
    if (parsed.title.isEmpty) return; // 只有语法没有标题，忽略

    final repo = ref.read(taskRepoProvider);
    // 清单：优先 #名称，其次当前筛选的清单
    String? listId = ref.read(listFilterProvider);
    final name = parsed.listName;
    if (name != null && name.isNotEmpty) {
      final existing = await repo.findListByName(name);
      listId = existing?.id ?? (await repo.addList(name)).id;
    }

    await repo.add(
      title: parsed.title,
      dueAt: parsed.dueAt,
      priority: parsed.priority,
      listId: listId,
      repeat: parsed.repeat,
    );
    _controller.clear();
    if (mounted) setState(() => _parsed = const QuickAddResult(title: ''));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final p = _parsed;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _controller,
            decoration: InputDecoration(
              hintText: '添加任务吧，防止又双叒叕忘了awa',
              prefixIcon: const Icon(Icons.add_task),
              suffixIcon: Padding(
                padding: const EdgeInsets.only(right: 4),
                child: IconButton.filledTonal(
                  icon: const Icon(Icons.send, size: 18),
                  tooltip: '添加',
                  onPressed: _submit,
                ),
              ),
              border: const OutlineInputBorder(),
            ),
            onChanged: _onChanged,
            onSubmitted: (_) => _submit(),
            textInputAction: TextInputAction.done,
          ),
          // 解析预览：让人在按下回车前就知道会被怎么解析
          if (p.hasExtras)
            Padding(
              padding: const EdgeInsets.only(top: 6, left: 4),
              child: Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  if (p.dueAt != null)
                    _PreviewChip(Icons.event, dueLabel(p.dueAt!)),
                  if (p.priority > 0)
                    _PreviewChip(Icons.flag,
                        ['', '低', '中', '高'][p.priority.clamp(0, 3)]),
                  if (p.listName != null)
                    _PreviewChip(Icons.folder_outlined, p.listName!),
                  if (p.repeat != null)
                    _PreviewChip(Icons.repeat, p.repeat!.describe()),
                ],
              ),
            ),
          if (p.hasExtras) const SizedBox(height: 2),
          if (p.hasExtras)
            Text('回车后标题为「${p.title}」',
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: theme.colorScheme.outline)),
        ],
      ),
    );
  }
}

class _PreviewChip extends StatelessWidget {
  const _PreviewChip(this.icon, this.text);

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: theme.colorScheme.secondaryContainer,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: theme.colorScheme.onSecondaryContainer),
          const SizedBox(width: 3),
          Text(text,
              style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onSecondaryContainer)),
        ],
      ),
    );
  }
}
