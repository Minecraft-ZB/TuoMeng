import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../core/lobby_controller.dart';
import '../../core/diagnostics.dart';

/// Local layout follows service + account, never a mutable nickname.
class ServerOrder {
  ServerOrder(Object scope)
    : _key = 'tuomeng.rail.${sha256.convert(utf8.encode(scope.toString()))}';
  final String _key;
  final _ids = <String>[];
  final _folders = <String, String>{};
  final _folded = <String>{};
  bool _edited = false;
  String? folder(Space space) => _folders[space.id];
  bool collapsed(String name) => _folded.contains(name);
  void fold(String name) {
    if (!_folded.remove(name)) _folded.add(name);
  }

  void assign(Space space, String name) {
    _folders.remove(space.id);
    if (name.trim().isNotEmpty) {
      _folders[space.id] = name.trim();
      _folded.remove(name.trim());
    }
  }

  List<Space> ordered(List<Space> spaces) {
    final available = {for (final s in spaces) s.id: s};
    final ordered = <Space>[
      for (final id in _ids) ?available.remove(id),
      ...available.values,
    ];
    final entries = groups(ordered);
    return entries.expand((e) => e.$2).toList();
  }

  List<(String?, List<Space>)> groups(List<Space> ordered) {
    final entries = <(String?, List<Space>)>[];
    final groups = <String, List<Space>>{};
    for (final s in ordered) {
      final name = folder(s);
      if (name == null) {
        entries.add((null, [s]));
        continue;
      }
      final group = groups.putIfAbsent(name, () {
        final list = <Space>[];
        entries.add((name, list));
        return list;
      });
      group.add(s);
    }
    return entries;
  }

  void move(List<Space> spaces, Space dragged, Space over) {
    if (dragged.id == over.id || !spaces.any((s) => s.id == dragged.id)) return;
    final order = ordered(spaces).map((s) => s.id).toList();
    final pos = order.indexOf(over.id);
    if (pos < 0) return;
    order.remove(dragged.id);
    order.insert(pos, dragged.id);
    _ids
      ..clear()
      ..addAll(order);
    assign(dragged, folder(over) ?? '');
  }

  Future<void> load() async {
    try {
      final raw = (await SharedPreferences.getInstance()).getString(_key);
      if (raw == null || _edited) return;
      final data = jsonDecode(raw) as Map;
      _ids.addAll((data['order'] as List).whereType<String>().toSet());
      _folders.addAll(Map<String, String>.from(data['groups'] as Map));
      _folded.addAll((data['folded'] as List).whereType<String>());
    } catch (e) {
      Diagnostics.event('app.error', {
        'category': 'lobby',
        'code': Diagnostics.code(e),
      }, level: 'warn');
    }
  }

  Future<bool> save(List<Space> spaces) async {
    _edited = true;
    final active = spaces.map((s) => s.id).toSet();
    _folders.removeWhere((k, v) => !active.contains(k));
    _folded.retainAll(_folders.values);
    final data = jsonEncode({
      'order': ordered(spaces).map((s) => s.id).toList(),
      'groups': _folders,
      'folded': _folded.toList(),
    });
    try {
      return await (await SharedPreferences.getInstance()).setString(
        _key,
        data,
      );
    } catch (e) {
      Diagnostics.event('app.error', {
        'category': 'lobby',
        'code': Diagnostics.code(e),
      }, level: 'warn');
      return false;
    }
  }
}

Future<String?> editGroup(
  BuildContext context,
  ServerOrder order,
  Space space,
  List<Space> all,
) {
  var value = order.folder(space) ?? '';
  final folders = all.map(order.folder).whereType<String>().toSet();
  return showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(
        '整理「${space.name}」',
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      scrollable: true,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextFormField(
            autofocus: true,
            initialValue: value,
            key: const Key('rail_group_name'),
            decoration: const InputDecoration(
              labelText: '分组名称',
              hintText: '例如  游戏搭子',
            ),
            onChanged: (v) => value = v,
            onFieldSubmitted: (v) => Navigator.pop(ctx, v.trim()),
          ),
          const SizedBox(height: 10),
          if (folders.isNotEmpty)
            Wrap(
              spacing: 6,
              children: [
                for (final label in folders)
                  ActionChip(
                    label: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    onPressed: () => Navigator.pop(ctx, label),
                  ),
              ],
            ),
          const Text(
            '长按左侧图标拖动排序，拖到其他分组即可移动。只改变本机显示。',
            style: TextStyle(fontSize: 12),
          ),
        ],
      ),
      actions: [
        if (order.folder(space) != null)
          TextButton(
            onPressed: () => Navigator.pop(ctx, ''),
            child: const Text('移出分组'),
          ),
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, value.trim()),
          child: const Text('保存'),
        ),
      ],
    ),
  );
}
