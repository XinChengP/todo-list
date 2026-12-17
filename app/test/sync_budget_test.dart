import 'package:drift/drift.dart' show TasksCompanion, Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:todo_app/db/database.dart';
import 'package:todo_app/sync/api_client.dart';
import 'package:todo_app/sync/settings_repository.dart';
import 'package:todo_app/sync/sync_engine.dart';

void main() {
  test('自动同步：连续触发只打一次 Worker（空数据 3 分钟节流）', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final settings = SettingsRepository(db);
    await settings.set('base_url', 'https://test.local');
    await settings.set('token', 't');
    await settings.set('combined_sync', '1');

    var hits = 0;
    final client = MockClient((req) async {
      hits++;
      return http.Response(
        '{"ok":true,"tasks":[],"lists":[],"logs":[],"pull":{"tasks":[],"lists":[],"logs":[],"cursor":1,"has_more":false}}',
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });

    final config = SyncConfig(baseUrl: 'https://test.local', token: 't');
    final engine = SyncEngine(db, settings);

    // 模拟：启动同步 + 回前台 + 再回前台（共 3 次触发，中间无脏数据）
    await engine.sync(config, client: client, light: true);
    await engine.sync(config, client: client, light: true);
    await engine.sync(config, client: client, light: true);

    expect(hits, 1, reason: '3 次自动触发应只产生 1 个 Worker 请求');
  });

  test('有脏数据时绕过节流，每次都同步', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final settings = SettingsRepository(db);
    await settings.set('base_url', 'https://test.local');
    await settings.set('token', 't');
    await settings.set('combined_sync', '1');

    var hits = 0;
    final client = MockClient((req) async {
      hits++;
      final body =
          '{"ok":true,"tasks":[],"lists":[],"logs":[],"pull":{"tasks":[],"lists":[],"logs":[],"cursor":1,"has_more":false}}';
      return http.Response(body, 200,
          headers: {'content-type': 'application/json; charset=utf-8'});
    });
    final config = SyncConfig(baseUrl: 'https://test.local', token: 't');
    final engine = SyncEngine(db, settings);

    // 第一次空同步建立时间戳
    await engine.sync(config, client: client, light: true);
    // 造脏数据
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.into(db.tasks).insert(TasksCompanion.insert(
          id: 'x1',
          createdAt: now,
          updatedAt: now,
          title: const Value('脏数据'),
          dirty: const Value(true),
        ));
    await engine.sync(config, client: client, light: true);

    expect(hits, 2, reason: '脏数据必须绕过节流立即上传');
  });
}
