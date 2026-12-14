import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';

class _RecordingMockStore extends MockStore {
  int lastUpdateTsWrites = 0;
  Future<void> Function(int writeIndex)? onBeforeLastUpdateTsWrite;

  @override
  Future<bool> set<T extends Object>(
    String key,
    T val, {
    StoreToObj<T>? toObj,
    bool? updateLastUpdateTsOnSet,
  }) async {
    if (key == lastUpdateTsKey) {
      final index = ++lastUpdateTsWrites;
      if (onBeforeLastUpdateTsWrite != null) {
        await onBeforeLastUpdateTsWrite!(index);
      }
    }
    return super.set(
      key,
      val,
      toObj: toObj,
      updateLastUpdateTsOnSet: updateLastUpdateTsOnSet,
    );
  }
}

extension on MockStore {
  Future<void> setWithTimestamp(String key, Object value, int timestamp) async {
    await set(key, value, updateLastUpdateTsOnSet: false);
    await updateLastUpdateTs(ts: timestamp, key: key);
  }
}

void main() {
  group('Mergeable.mergeStore', () {
    late MockStore store;

    setUp(() {
      store = MockStore();
    });

    test('合并空备份到空 store', () async {
      final backupData = <String, Object?>{};

      await Mergeable.mergeStore(
        backupData: backupData,
        store: store,
        force: false,
      );

      expect(store.keys(), <String>{});
    });

    test('备份有但当前没有 - 备份时间戳更新', () async {
      final backupData = <String, Object?>{
        'key1': 'value1',
        'key2': 42,
        store.lastUpdateTsKey: {'key1': 2000, 'key2': 2000},
      };

      await Mergeable.mergeStore(
        backupData: backupData,
        store: store,
        force: false,
      );

      expect(store.get('key1'), 'value1');
      expect(store.get('key2'), 42);
      expect(store.lastUpdateTs?['key1'], 2000);
      expect(store.lastUpdateTs?['key2'], 2000);
    });

    test('an entry this device never had is taken even without a timestamp', () async {
      const internalKey = '${StoreDefaults.prefixKey}untracked';
      await store.updateLastUpdateTs(ts: 2000, key: 'deletedLocally');
      await store.updateLastUpdateTs(ts: 0, key: 'zeroMarkerDeleted');

      final changed = await Mergeable.mergeStore(
        backupData: <String, Object?>{
          'key1': 'value1',
          'stampedKey': 'value2',
          'deletedLocally': 'stale',
          'zeroMarkerDeleted': 'stale',
          internalKey: 'internal_val',
          store.lastUpdateTsKey: {'stampedKey': 1500},
        },
        store: store,
        force: false,
      );

      expect(changed, isTrue);
      expect(store.get('key1'), 'value1');
      expect(store.lastUpdateTs?['key1'], greaterThan(0));
      expect(store.get('stampedKey'), 'value2');
      expect(store.lastUpdateTs?['stampedKey'], 1500);
      expect(store.get('deletedLocally'), isNull);
      expect(store.get('zeroMarkerDeleted'), isNull);
      expect(store.get(internalKey), isNull);
    });

    test('force deletion of an untimestamped key leaves a positive tombstone blocking untimestamped resurrection', () async {
      await store.set('legacyKey', 'local', updateLastUpdateTsOnSet: false);

      final deleted = await Mergeable.mergeStore(
        backupData: const <String, Object?>{},
        store: store,
        force: true,
      );

      expect(deleted, isTrue);
      expect(store.get('legacyKey'), isNull);
      expect(store.lastUpdateTs?['legacyKey'], greaterThan(0));

      final resurrected = await Mergeable.mergeStore(
        backupData: const <String, Object?>{'legacyKey': 'stale'},
        store: store,
        force: false,
      );

      expect(resurrected, isFalse);
      expect(store.get('legacyKey'), isNull);
    });

    test('备份有但当前没有 - 备份时间戳旧（应忽略）', () async {
      // 先设置当前 store 的时间戳
      store.updateLastUpdateTs(ts: 3000, key: 'key1');

      final backupData = <String, Object?>{
        'key1': 'old_value',
        store.lastUpdateTsKey: {'key1': 1000},
      };

      await Mergeable.mergeStore(
        backupData: backupData,
        store: store,
        force: false,
      );

      expect(store.get('key1'), null); // 不应该添加旧数据
    });

    test('当前有但备份没有 - 备份时间戳更新（应删除）', () async {
      // 设置当前数据
      await store.setWithTimestamp('key1', 'current_value', 1000);

      final backupData = <String, Object?>{
        store.lastUpdateTsKey: {
          'key1': 2000, // 备份的时间戳更新，表示已删除
        },
      };

      await Mergeable.mergeStore(
        backupData: backupData,
        store: store,
        force: false,
      );

      expect(store.get('key1'), null); // 应该被删除
    });

    test('当前有但备份没有 - 当前时间戳更新（应保留）', () async {
      // 设置当前数据
      await store.setWithTimestamp('key1', 'current_value', 3000);

      final backupData = <String, Object?>{
        store.lastUpdateTsKey: {
          'key1': 1000, // 备份的时间戳旧
        },
      };

      await Mergeable.mergeStore(
        backupData: backupData,
        store: store,
        force: false,
      );

      expect(store.get('key1'), 'current_value'); // 应该保留
    });

    test('都有 key - 备份时间戳更新', () async {
      // 设置当前数据
      await store.setWithTimestamp('key1', 'current_value', 1000);

      final backupData = <String, Object?>{
        'key1': 'backup_value',
        store.lastUpdateTsKey: {'key1': 2000},
      };

      await Mergeable.mergeStore(
        backupData: backupData,
        store: store,
        force: false,
      );

      expect(store.get('key1'), 'backup_value');
      expect(store.lastUpdateTs?['key1'], 2000);
    });

    test('都有 key - 当前时间戳更新', () async {
      // 设置当前数据
      await store.setWithTimestamp('key1', 'current_value', 3000);

      final backupData = <String, Object?>{
        'key1': 'backup_value',
        store.lastUpdateTsKey: {'key1': 1000},
      };

      await Mergeable.mergeStore(
        backupData: backupData,
        store: store,
        force: false,
      );

      expect(store.get('key1'), 'current_value');
      expect(store.lastUpdateTs?['key1'], 3000);
    });

    test('force = true 时优先使用备份数据', () async {
      // 设置当前数据
      await store.setWithTimestamp('key1', 'current_value', 3000);
      await store.setWithTimestamp('key2', 'current_value2', 3000);

      final backupData = <String, Object?>{
        'key1': 'backup_value',
        'key3': 'backup_value3',
        store.lastUpdateTsKey: {
          'key1': 1000, // 即使备份时间戳旧
          'key2': 1000,
          'key3': 1000,
        },
      };

      await Mergeable.mergeStore(
        backupData: backupData,
        store: store,
        force: true,
      );

      expect(store.get('key1'), 'backup_value'); // 使用备份值
      expect(store.get('key2'), null); // 备份中没有，被删除
      expect(store.get('key3'), 'backup_value3'); // 新增
    });

    test('时间戳格式 - JSON 字符串', () async {
      final backupData = <String, Object?>{
        'key1': 'value1',
        store.lastUpdateTsKey: '{"key1": 2000}',
      };

      await Mergeable.mergeStore(
        backupData: backupData,
        store: store,
        force: false,
      );

      expect(store.get('key1'), 'value1');
      expect(store.lastUpdateTs?['key1'], 2000);
    });

    test('时间戳格式 - 单个整数', () async {
      final backupData = <String, Object?>{
        'key1': 'value1',
        'key2': 'value2',
        store.lastUpdateTsKey: 2000,
      };

      await Mergeable.mergeStore(
        backupData: backupData,
        store: store,
        force: false,
      );

      expect(store.get('key1'), 'value1');
      expect(store.get('key2'), 'value2');
      expect(store.lastUpdateTs?['key1'], 2000);
      expect(store.lastUpdateTs?['key2'], 2000);
    });

    test('时间戳格式 - Map', () async {
      final backupData = <String, Object?>{
        'key1': 'value1',
        store.lastUpdateTsKey: {'key1': 2000},
      };

      await Mergeable.mergeStore(
        backupData: backupData,
        store: store,
        force: false,
      );

      expect(store.get('key1'), 'value1');
      expect(store.lastUpdateTs?['key1'], 2000);
    });

    test('复杂场景 - 多个 key 混合操作', () async {
      // 设置当前数据
      await store.setWithTimestamp('keep1', 'current_keep1', 3000);
      await store.setWithTimestamp('update1', 'current_update1', 1000);
      await store.setWithTimestamp('delete1', 'current_delete1', 1000);

      final backupData = <String, Object?>{
        'keep1': 'backup_keep1',
        'update1': 'backup_update1',
        'new1': 'backup_new1',
        store.lastUpdateTsKey: {
          'keep1': 1000, // 备份旧，保留当前
          'update1': 2000, // 备份新，更新
          'delete1': 2000, // 备份新但无数据，删除
          'new1': 2000, // 新增
        },
      };

      await Mergeable.mergeStore(
        backupData: backupData,
        store: store,
        force: false,
      );

      expect(store.get('keep1'), 'current_keep1');
      expect(store.get('update1'), 'backup_update1');
      expect(store.get('delete1'), null);
      expect(store.get('new1'), 'backup_new1');

      expect(store.lastUpdateTs?['keep1'], 3000);
      expect(store.lastUpdateTs?['update1'], 2000);
      expect(store.lastUpdateTs?['new1'], 2000);
    });

    test('null 值处理', () async {
      await store.setWithTimestamp('key1', 'value1', 1000);

      final backupData = <String, Object?>{
        'key1': null,
        store.lastUpdateTsKey: {'key1': 2000},
      };

      await Mergeable.mergeStore(
        backupData: backupData,
        store: store,
        force: false,
      );

      expect(store.get('key1'), null); // 应该删除
    });

    test('内部 key 处理', () async {
      const internalKey = '${StoreDefaults.prefixKey}internal';
      await store.setWithTimestamp(internalKey, 'internal_value', 1000);

      final backupData = <String, Object?>{
        internalKey: 'backup_internal',
        'normal_key': 'normal_value',
        store.lastUpdateTsKey: {internalKey: 2000, 'normal_key': 2000},
      };

      await Mergeable.mergeStore(
        backupData: backupData,
        store: store,
        force: false,
      );

      expect(store.get(internalKey), 'backup_internal');
      expect(store.get('normal_key'), 'normal_value');
    });

    test('remote deletion stamps tombstone with remote bakTs', () async {
      await store.setWithTimestamp('key1', 'current_value', 1000);

      final changed = await Mergeable.mergeStore(
        backupData: {
          store.lastUpdateTsKey: {'key1': 2500},
        },
        store: store,
        force: false,
      );

      expect(changed, isTrue);
      expect(store.get('key1'), isNull);
      expect(store.lastUpdateTs?['key1'], 2500);
    });

    test(
      'equal value with newer remote timestamp adopts remote bakTs',
      () async {
        await store.setWithTimestamp('key1', 'same_value', 1000);

        final changed = await Mergeable.mergeStore(
          backupData: {
            'key1': 'same_value',
            store.lastUpdateTsKey: {'key1': 2500},
          },
          store: store,
          force: false,
        );

        expect(changed, isFalse);
        expect(store.get('key1'), 'same_value');
        expect(store.lastUpdateTs?['key1'], 2500);
      },
    );

    test('equal Map and List values with newer bakTs adopt bakTs without rewriting', () async {
      await store.setWithTimestamp('mapKey', {
        'a': [1, 2],
        'b': {'x': true},
      }, 1000);
      await store.setWithTimestamp('listKey', ['alpha', 'beta'], 1000);

      final changed = await Mergeable.mergeStore(
        backupData: {
          'mapKey': {
            'a': [1, 2],
            'b': {'x': true},
          },
          'listKey': ['alpha', 'beta'],
          store.lastUpdateTsKey: {'mapKey': 2500, 'listKey': 2600},
        },
        store: store,
        force: false,
      );

      expect(changed, isFalse);
      expect(store.lastUpdateTs?['mapKey'], 2500);
      expect(store.lastUpdateTs?['listKey'], 2600);
    });

    test('force deletion with zero bakTs preserves local curTs for absent and null keys', () async {
      await store.setWithTimestamp('absentKey', 'v1', 3000);
      await store.setWithTimestamp('nullKey', 'v2', 4000);

      final changed = await Mergeable.mergeStore(
        backupData: {
          'nullKey': null,
          store.lastUpdateTsKey: {'absentKey': 0, 'nullKey': 0},
        },
        store: store,
        force: true,
      );

      expect(changed, isTrue);
      expect(store.get('absentKey'), isNull);
      expect(store.get('nullKey'), isNull);
      expect(store.lastUpdateTs?['absentKey'], 3000);
      expect(store.lastUpdateTs?['nullKey'], 4000);
    });

    test('force deletion with positive maxBakTs preserves higher deletion timestamps against older restores', () async {
      await store.setWithTimestamp('absentKey', 'v1', 4000);
      await store.setWithTimestamp('nullKey', 'v2', 4500);
      await store.setWithTimestamp('keptKey', 'old', 500);

      final changed = await Mergeable.mergeStore(
        backupData: {
          'nullKey': null,
          'keptKey': 'restored',
          store.lastUpdateTsKey: {
            'absentKey': 1000,
            'nullKey': 1000,
            'keptKey': 1000,
          },
        },
        store: store,
        force: true,
      );

      expect(changed, isTrue);
      expect(store.get('absentKey'), isNull);
      expect(store.get('nullKey'), isNull);
      expect(store.get('keptKey'), 'restored');
      expect(store.lastUpdateTs?['absentKey'], 4000);
      expect(store.lastUpdateTs?['nullKey'], 4500);
      expect(store.lastUpdateTs?['keptKey'], 1000);

      // A later normal backup carrying the old values at 2000 must not
      // resurrect the deleted keys.
      final resurrected = await Mergeable.mergeStore(
        backupData: {
          'absentKey': 'stale',
          'nullKey': 'stale',
          store.lastUpdateTsKey: {'absentKey': 2000, 'nullKey': 2000},
        },
        store: store,
        force: false,
      );
      expect(resurrected, isFalse);
      expect(store.get('absentKey'), isNull);
      expect(store.get('nullKey'), isNull);
    });

    test('Set deep comparison matches each element distinctly', () async {
      await store.setWithTimestamp('setKey', {
        [1],
        [2],
      }, 1000);

      final changed = await Mergeable.mergeStore(
        backupData: {
          'setKey': {
            [1],
            [1],
          },
          store.lastUpdateTsKey: {'setKey': 2500},
        },
        store: store,
        force: false,
      );

      expect(changed, isTrue);
      expect(store.get<Set<Object?>>('setKey'), hasLength(2));
      expect(
        store
            .get<Set<Object?>>('setKey')!
            .every((e) => e is List && e.length == 1 && e.first == 1),
        isTrue,
      );
      expect(store.lastUpdateTs?['setKey'], 2500);
    });

    test('force finalizer batches timestamp advances into a single write and skips no-ops', () async {
      final recorded = _RecordingMockStore();
      await recorded.setWithTimestamp('a', 'v1', 100);
      await recorded.setWithTimestamp('b', 'v2', 200);
      await recorded.setWithTimestamp('c', 'v3', 300);
      await recorded.setWithTimestamp('newer', 'v4', 5000);
      recorded.lastUpdateTsWrites = 0;

      final backupData = <String, Object?>{
        'a': 'v1',
        'b': 'v2',
        'c': 'v3',
        'newer': 'v4',
        recorded.lastUpdateTsKey: {
          'a': 100,
          'b': 200,
          'c': 300,
          'newer': 1000,
        },
      };

      final firstChanged = await Mergeable.mergeStore(
        backupData: backupData,
        store: recorded,
        force: true,
      );

      expect(firstChanged, isTrue);
      expect(recorded.lastUpdateTsWrites, 1);
      expect(recorded.lastUpdateTs, {
        'a': 1000,
        'b': 1000,
        'c': 1000,
        'newer': 5000,
      });

      final secondChanged = await Mergeable.mergeStore(
        backupData: backupData,
        store: recorded,
        force: true,
      );

      expect(secondChanged, isFalse);
      expect(recorded.lastUpdateTsWrites, 1);
    });

    test('force finalizer preserves newer concurrent timestamp edits', () async {
      final recorded = _RecordingMockStore();
      await recorded.setWithTimestamp('a', 'v1', 100);
      await recorded.setWithTimestamp('b', 'v2', 200);
      await recorded.setWithTimestamp('c', 'v3', 1000);
      recorded.lastUpdateTsWrites = 0;

      final concurrentWriteEntered = Completer<void>();
      final releaseConcurrentWrite = Completer<void>();
      recorded.onBeforeLastUpdateTsWrite = (index) async {
        if (index == 1) {
          concurrentWriteEntered.complete();
          await releaseConcurrentWrite.future;
        }
      };

      final concurrentEdit = recorded.updateLastUpdateTs(ts: 5000, key: 'a');
      await concurrentWriteEntered.future;

      final mergeFuture = Mergeable.mergeStore(
        backupData: {
          'a': 'v1',
          'b': 'v2',
          'c': 'v3',
          recorded.lastUpdateTsKey: {'a': 100, 'b': 200, 'c': 1000},
        },
        store: recorded,
        force: true,
      );

      // Yield so mergeStore reaches advanceLastUpdateTs while concurrentEdit
      // still holds the timestamp mutation queue.
      await Future<void>.delayed(Duration.zero);
      releaseConcurrentWrite.complete();

      await concurrentEdit;
      final changed = await mergeFuture;

      expect(changed, isTrue);
      expect(recorded.lastUpdateTsWrites, 2);
      expect(recorded.lastUpdateTs, {
        'a': 5000,
        'b': 1000,
        'c': 1000,
      });
    });
  });
}
