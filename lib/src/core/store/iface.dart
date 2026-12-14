import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/method_channel_shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:shared_preferences_platform_interface/types.dart';
import 'package:sqlite3/sqlite3.dart';

part 'hive.dart';
part 'pref.dart';
part 'pref_file.dart';
part 'mock.dart';
part 'sqlite.dart';

/// {@template store_from_to}
/// Converts values whose types are not supported by the store.
///
/// It runs synchronously on the main thread, so avoid expensive conversions.
/// {@endtemplate}
typedef StoreFromObj<T extends Object> = T? Function(Object? val);

/// {@macro store_from_to}
typedef StoreToObj<T extends Object> = Object? Function(T? value);

/// The interface of any [KvStore].
///
/// A store may be backed by `shared_preferences`, Hive, or SQLite.
///
/// {@template store_last_update_ts}
/// One timestamp tracks the latest update to any data in the store.
/// {@endtemplate}
sealed class KvStore {
  /// Serializes changes that read, replace, or restore [lastUpdateTs].
  ///
  /// The map is persisted as one value, so two asynchronous writers cannot
  /// safely read it independently and both write their own modified copy.
  Future<void>? _lastUpdateTsMutation;

  /// Get the key for the last update timestamp.
  final String lastUpdateTsKey;

  /// {@template store_updateLastUpdateTsOn}
  /// Whether to update the last update timestamp when modifying the store.
  /// Default is [StoreDefaults.defaultUpdateLastUpdateTs].
  /// {@endtemplate}
  final bool updateLastUpdateTsOnSet;

  /// {@macro store_updateLastUpdateTsOn}
  final bool updateLastUpdateTsOnRemove;

  /// {@macro store_updateLastUpdateTsOn}
  final bool updateLastUpdateTsOnClear;

  /// Name of the store
  final String name;

  KvStore({
    required this.name,
    this.updateLastUpdateTsOnSet = StoreDefaults.defaultUpdateLastUpdateTs,
    this.updateLastUpdateTsOnRemove = StoreDefaults.defaultUpdateLastUpdateTs,
    this.updateLastUpdateTsOnClear = StoreDefaults.defaultUpdateLastUpdateTs,
    this.lastUpdateTsKey = StoreDefaults.defaultLastUpdateTsKey,
  });

  /// Get the value of the key.
  ///
  /// If [T] is specified, the store will try to convert the value to [T] by
  /// calling [fromObj].
  T? get<T extends Object>(String key, {StoreFromObj<T>? fromObj});

  /// Set the value of the key.
  ///
  /// {@template store_set}
  /// - If [T] is specified, the store will try to convert the value to string by
  /// calling [toObj].
  /// - If you want to set to `null`, use [remove] instead.
  /// {@endtemplate}
  FutureOr<bool> set<T extends Object>(
    String key,
    T val, {
    StoreToObj<T>? toObj,
    bool? updateLastUpdateTsOnSet,
  });

  /// Set the map of key-value pairs.
  ///
  /// {@macro store_set}
  FutureOr<bool> setAll<T extends Object>(
    Map<String, T> map, {
    StoreToObj<T>? toObj,
    bool? updateLastUpdateTsOnSet,
  }) async {
    for (final entry in map.entries) {
      final res = await set(entry.key, entry.value, toObj: toObj, updateLastUpdateTsOnSet: updateLastUpdateTsOnSet);
      if (!res) {
        dprintWarn('setAll()', 'failed to set ${entry.key}');
        return false;
      }
    }
    return true;
  }

  /// Get all keys.
  ///
  /// {@template store_include_internal_keys}
  /// - [includeInternalKeys] is whether to include the internal keys.
  /// {@endtemplate}
  FutureOr<Set<String>> keys({bool includeInternalKeys = StoreDefaults.defaultIncludeInternalKeys});

  /// Remove the key.
  FutureOr<bool> remove(String key, {bool? updateLastUpdateTsOnRemove});

  /// Clear the store.
  FutureOr<bool> clear({bool? updateLastUpdateTsOnClear});

  /// Update the last update timestamp.
  ///
  /// - [ts] You can override the timestamp by this.
  /// - [key] is the key of map(`store.lastUpdateTsKey`) to the last update timestamp.
  /// If [key] is `null`, it's triggered by [clear].
  ///
  /// {@macro store_last_update_ts}
  ///
  /// [mutation] must not call [updateLastUpdateTs] or [clear] on this store:
  /// this queue is intentionally non-reentrant.
  Future<T> _serializeLastUpdateTsMutation<T>(
    FutureOr<T> Function() mutation,
  ) {
    final previous = _lastUpdateTsMutation;
    final current = previous == null
        ? Future<T>.sync(mutation)
        : previous.then((_) => Future<T>.sync(mutation));

    // Keep the queue usable after a failed persistence operation.
    final completion = current.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _lastUpdateTsMutation = completion;
    completion.then<void>((_) {
      if (identical(_lastUpdateTsMutation, completion)) {
        _lastUpdateTsMutation = null;
      }
    });
    return current;
  }

  Future<bool> _updateLastUpdateTs({int? ts, required String? key}) async {
    // Not stamped on purpose: nothing failed.
    if (key != null && isDeviceLocalKey(key)) return true;
    if (key != null && isInternalKey(key)) {
      // dprintWarn('updateLastUpdateTs()', 'key `$key` is an internal key, ignored.');
      return false;
    }

    var map = <String, int>{};
    try {
      final fetched = lastUpdateTs;
      if (fetched != null) {
        map = fetched;
      }
    } catch (_) {}
    ts ??= SyncClock.now();
    if (key != null) {
      map[key] = ts;
    } else {
      // Set all keys to the current timestamp.
      for (final k in map.keys) {
        map[k] = ts;
      }
    }
    // The map itself, not a string holding it. A backend encodes what it is
    // given — `SqliteStore.set` calls `json.encode` on it — so encoding here
    // too stored `"{\"a\":1}"`: twice the bytes, and unreadable as anything
    // but one escaped line wherever the store is shown.
    //
    // No migration: this row is rewritten on the next write to the store,
    // which is to say almost immediately. Until then the string branch in
    // [lastUpdateTs] reads it, as it already did for Hive.
    return await set(lastUpdateTsKey, map, updateLastUpdateTsOnSet: false);
  }

  /// Told by a [SqliteStore] of every edit a sync carries, in the transaction
  /// that writes it (a throw undoes the write; what it writes to [SqliteDb]
  /// commits or rolls back with the edit): the store, the key, and the
  /// value as stored (JSON; null for a removal). Not for internal or
  /// device-local keys, nor for a write that does not stamp (a restore, a
  /// migration). [PrefStore] and [HiveStore] hold nothing synced and do not
  /// report. ServerBox records its sync ops here.
  static void Function(KvStore store, String key, String? json)? onEdit;

  /// Calls [onEdit] for [key] when it is an edit a sync carries.
  void _edited(String key, String? json) {
    if (isInternalKey(key) || isDeviceLocalKey(key)) return;
    onEdit?.call(this, key, json);
  }

  Future<bool> updateLastUpdateTs({int? ts, required String? key}) =>
      _serializeLastUpdateTsMutation(
        () => _updateLastUpdateTs(ts: ts, key: key),
      );

  /// [updateLastUpdateTs] for many keys at once, each to its own [stamps]
  /// time: the map read and written once.
  Future<bool> updateLastUpdateTsOf(Map<String, int> stamps) =>
      _serializeLastUpdateTsMutation(() async {
        var map = <String, int>{};
        try {
          map = lastUpdateTs ?? map;
        } catch (_) {}
        for (final MapEntry(:key, :value) in stamps.entries) {
          if (isDeviceLocalKey(key) || isInternalKey(key)) continue;
          map[key] = value;
        }
        return await set(lastUpdateTsKey, map, updateLastUpdateTsOnSet: false);
      });

  /// Advances every tracked timestamp in [lastUpdateTs] below [minTs] up to
  /// [minTs], preserving entries already at or above [minTs].
  ///
  /// Runs as one serialized metadata mutation so concurrent edits are not
  /// overwritten and all raised entries are persisted in a single write.
  /// Returns `true` if at least one tracked timestamp was raised and persisted.
  Future<bool> advanceLastUpdateTs(int minTs) =>
      _serializeLastUpdateTsMutation(() async {
        Map<String, int>? current;
        try {
          current = lastUpdateTs;
        } catch (_) {}
        if (current == null || current.isEmpty) return false;

        final updated = Map<String, int>.of(current);
        var changed = false;
        for (final MapEntry(:key, :value) in current.entries) {
          if (isDeviceLocalKey(key) || isInternalKey(key)) continue;
          if (value < minTs) {
            updated[key] = minTs;
            changed = true;
          }
        }
        if (!changed) return false;
        return await set(
          lastUpdateTsKey,
          updated,
          updateLastUpdateTsOnSet: false,
        );
      });

  /// Get the last update timestamp.
  ///
  /// {@macro store_last_update_ts}
  Map<String, int>? get lastUpdateTs {
    final ts = _readLastUpdateTs();
    // Stamped by builds before the key was device-local.
    // TODO: rm once no store can still hold such a stamp.
    ts?.removeWhere((key, _) => isDeviceLocalKey(key));
    return ts;
  }

  Map<String, int>? _readLastUpdateTs() {
    final ts = get<Map<String, int>>(lastUpdateTsKey, fromObj: (raw) {
      if (raw is String) {
        return Map<String, int>.from(json.decode(raw) as Map);
      } else if (raw is Map<String, int>) {
        return Map.of(raw);
      } else if (raw is Map) {
        // A JSON round-trip widens this to `Map<String, dynamic>`, and so did
        // a Hive box to `Map<dynamic, dynamic>`. Matching only the exact type
        // above meant any store that had been through either handed back null
        // and silently restarted its timestamps from zero.
        return {
          for (final e in raw.entries)
            if (e.key is String && e.value is num)
              e.key as String: (e.value as num).toInt(),
        };
      }
      return null;
    });
    return ts;
  }

  /// Whether [key] describes this device rather than anything synced: never
  /// stamped, and left out of [lastUpdateTs]. None by default.
  bool isDeviceLocalKey(String key) => false;

  /// Whether the key is an internal key.
  bool isInternalKey(String key) {
    return key.startsWith(StoreDefaults.prefixKey) || key.startsWith(StoreDefaults.prefixKeyOld);
  }

  /// Get all the key-value pairs.
  ///
  /// If you want a map result, use [getAllMap] instead.
  ///
  /// {@macro store_include_internal_keys}
  Stream<(String, Object?)> getAll({
    bool includeInternalKeys = StoreDefaults.defaultIncludeInternalKeys,
  }) async* {
    for (final key in await keys(includeInternalKeys: includeInternalKeys)) {
      yield (key, get(key));
    }
  }

  /// Get all the key-value pairs as a map.
  ///
  /// If you want a stream result, use [getAll] instead.
  ///
  /// {@macro store_include_internal_keys}
  FutureOr<Map<String, Object?>> getAllMap({
    bool includeInternalKeys = StoreDefaults.defaultIncludeInternalKeys,
  }) async {
    final keys = await this.keys(includeInternalKeys: includeInternalKeys);
    final map = Map.fromIterables(keys, keys.map((key) => get(key)));
    return map;
  }

  /// Get all the key-value pairs as a [Map<T>].
  ///
  /// Generic version of [getAllMap].
  ///
  /// {@macro store_include_internal_keys}
  FutureOr<Map<String, T>> getAllMapTyped<T extends Object>({
    bool includeInternalKeys = StoreDefaults.defaultIncludeInternalKeys,
    StoreFromObj<T>? fromStr,
  }) async {
    final keys = await this.keys(includeInternalKeys: includeInternalKeys);
    final map = <String, T>{};
    for (final key in keys) {
      final val = get(key);
      if (val is T) {
        map[key] = val;
        continue;
      }
      if (val is String) {
        try {
          final converted = fromStr?.call(val);
          if (converted is T) {
            map[key] = converted;
            continue;
          }
        } catch (e) {
          dprintWarn('getAllMapTyped()', 'convert `$key`: $e');
        }
      }
    }
    return map;
  }

  /// Print the formatted warning msg.
  void dprintWarn(String fn, String msg) {
    dprint('$runtimeType.$fn $msg');
  }
}

/// The interface of a single Property in any [KvStore].
///
/// Such as the `user_token` in `shared_preferences`, `user` in `hive`, etc.
abstract class StoreProp<T extends Object> {
  /// The key of the property.
  final String key;

  /// Convert the value(string) to [T].
  final StoreFromObj<T>? fromObj;

  /// Convert the value to string.
  final StoreToObj<T>? toObj;

  /// Whether to update the last update timestamp when setting a value for this property.
  ///
  /// {@macro store_last_update_ts}
  final bool updateLastUpdateTsOnSetProp;

  /// {@template store_prop_constructor}
  /// Constructor.
  ///
  /// - [key] is the key of the property.
  /// - [fromObj] & [toObj], you can refer to [StoreFromObj] & [StoreToObj].
  /// - [store] is the store of the property.
  /// - [updateLastUpdateTsOnSetProp] is whether to update the last update timestamp
  ///of this [KvStore] when setting a value for this property.
  /// {@endtemplate}
  const StoreProp(
    this.key, {
    this.fromObj,
    this.toObj,
    this.updateLastUpdateTsOnSetProp = StoreDefaults.defaultUpdateLastUpdateTs,
  });

  /// It's [KvStore].
  KvStore get store;

  /// Get the value of the key.
  T? get() => store.get(key, fromObj: fromObj);

  /// Set the value of the key.
  ///
  /// If you want to set `null`, use `remove()` instead.
  Future<void> set(T value) async {
    final saved = await store.set(
      key,
      value,
      toObj: toObj,
      updateLastUpdateTsOnSet: updateLastUpdateTsOnSet,
    );
    if (!saved) {
      throw StateError('Failed to persist "$key"');
    }
  }

  /// Remove the key.
  Future<void> remove() async {
    if (!await store.remove(key)) {
      throw StateError('Failed to remove "$key"');
    }
  }

  /// {@template store_prop_listenable}
  /// Get the [ValueListenable] of the key.
  ///
  /// It's used to listen to the value changes.
  /// {@endtemplate}
  ValueListenable<T?> listenable();

  /// Whether to update the last update timestamp when setting a value depends on
  /// both [updateLastUpdateTsOnSetProp] && [updateLastUpdateTsOnSet].
  ///
  /// {@macro store_last_update_ts}
  bool get updateLastUpdateTsOnSet => store.updateLastUpdateTsOnSet && updateLastUpdateTsOnSetProp;
}

/// The interface of a single Property in any [KvStore] which has a default value.
///
/// Such as the `user_token` in `shared_preferences`, `user` in `hive`, etc.
abstract class StorePropDefault<T extends Object> extends StoreProp<T> {
  /// The default value of the property.
  final T defaultValue;

  /// Constructor.
  ///
  /// - [key] is the key of the property.
  /// - [defaultValue] is the default value of the property.
  /// - [fromObj] & [toObj], you can refer to [StoreFromObj] & [StoreToObj].
  const StorePropDefault(
    super.key,
    this.defaultValue, {
    super.fromObj,
    super.toObj,
    super.updateLastUpdateTsOnSetProp = StoreDefaults.defaultUpdateLastUpdateTs,
  });

  /// Get the value of the key.
  @override
  T get() => store.get(key, fromObj: fromObj) ?? defaultValue;

  /// Set the value of the key.
  @override
  Future<void> set(T value) => super.set(value);

  /// {@macro store_prop_listenable}
  @override
  ValueListenable<T> listenable();
}

/// The keys used internally in the store.
extension StoreDefaults on KvStore {
  /// {@template store_defaults_prefix_key}
  /// The prefix of the internal keys.
  ///
  /// If you want to export data from the store, you can ignore the keys with this prefix.
  /// {@endtemplate}
  static const prefixKey = '__lkpt_';

  /// {@macro store_defaults_prefix_key}
  static const prefixKeyOld = '_sbi_';

  /// The key for the last update timestamp.
  static const defaultLastUpdateTsKey = '${prefixKey}lastUpdateTs';

  /// Update the last update timestamp by default.
  static const defaultUpdateLastUpdateTs = true;

  /// NOT Include the internal keys by default.
  static const defaultIncludeInternalKeys = false;
}
