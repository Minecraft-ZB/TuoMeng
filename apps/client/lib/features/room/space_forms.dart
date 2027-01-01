import 'package:flutter/material.dart';
import '../../core/space_client.dart';
import '../dream_ui.dart';
import '../secret_toggle.dart';
import 'space_shared.dart';

Future<bool> confirmSpaceAction(
  BuildContext context,
  String title,
  String body,
  String label, {
  bool danger = false,
}) async =>
    await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: danger
                ? FilledButton.styleFrom(
                    backgroundColor: dreamCoral,
                    foregroundColor: nightBase,
                  )
                : null,
            child: Text(label),
          ),
        ],
      ),
    ) ??
    false;

/// Keep form state and a failed save in the same window; a rejected password,
/// duplicate channel name or changed permission must not pop the panel.
Future<T?> showSpaceEditor<T extends Object>(
  BuildContext context, {
  required String title,
  String submitLabel = '保存',
  bool danger = false,
  required List<Widget> Function(StateSetter change, VoidCallback submit)
  fields,
  required Future<T> Function() save,
  bool Function()? enabled,
}) {
  String? problem;
  bool busy = false;
  return showDialog<T>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => StatefulBuilder(
      builder: (context, setState) {
        final valid = enabled?.call() ?? true;
        Future<void> submit() async {
          if (!valid || busy) return;
          setState(() {
            busy = true;
            problem = null;
          });
          try {
            final result = await save();
            if (context.mounted) Navigator.of(context).pop(result);
          } catch (e) {
            if (context.mounted) {
              setState(() {
                problem = e is FormatException ? e.message : spaceError(e);
                busy = false;
              });
            }
          }
        }

        return PopScope(
          canPop: !busy,
          child: Dialog(
            insetPadding: const EdgeInsets.symmetric(
              horizontal: 16,
              vertical: 14,
            ),
            child: SizedBox(
              width: 460,
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontSize: 19,
                        fontWeight: FontWeight.w700,
                        color: danger ? dreamCoral : moonlight,
                      ),
                    ),
                    const SizedBox(height: 18),
                    IgnorePointer(
                      ignoring: busy,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: fields(setState, submit),
                      ),
                    ),
                    if (problem != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 12),
                        child: Text(
                          problem!,
                          style: const TextStyle(
                            color: dreamCoral,
                            fontSize: 13,
                          ),
                        ),
                      ),
                    const SizedBox(height: 18),
                    Wrap(
                      alignment: WrapAlignment.end,
                      spacing: 10,
                      runSpacing: 6,
                      children: [
                        TextButton(
                          onPressed: busy
                              ? null
                              : () => Navigator.of(ctx).pop(),
                          child: const Text('取消'),
                        ),
                        FilledButton(
                          key: const Key('space_editor_submit'),
                          onPressed: busy || !valid ? null : submit,
                          style: danger
                              ? FilledButton.styleFrom(
                                  backgroundColor: dreamCoral,
                                  foregroundColor: nightBase,
                                )
                              : null,
                          child: busy
                              ? const SizedBox.square(
                                  dimension: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : Text(submitLabel),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    ),
  );
}

Future<bool> confirmDeleteSpace(
  BuildContext context,
  SpaceClient client,
) async {
  // Two teams can have the same name. Display the current invitation ID
  // and membership count for the exact team that will be deleted.
  late final SpaceDetail data;
  try {
    data = await client.detail();
  } catch (e) {
    if (context.mounted) showSpaceNotice(context, spaceError(e));
    return false;
  }
  if (!context.mounted || ModalRoute.of(context)?.isCurrent != true) {
    return false;
  }
  if (!data.owner) {
    showSpaceNotice(context, '只有房主可以删除服务器。');
    return false;
  }
  if (data.channels.any((c) => c.people > 0)) {
    showSpaceNotice(context, '请等所有人离开语音频道后再删除。');
    return false;
  }
  final name = data.name.isEmpty ? client.name : data.name;
  final summary = [
    if (data.inviteCode != null) '加入 ID  ${data.inviteCode}',
    '${data.members.where((m) => !m.blocked).length} 位成员',
    '${data.channels.length} 个频道',
  ].join('  ·  ');
  String typed = '';
  final result = await showSpaceEditor<bool>(
    context,
    title: '永久删除「$name」？',
    submitLabel: '永久删除',
    danger: true,
    enabled: () => typed == name && typed.isNotEmpty,
    fields: (change, submit) => [
      Text(
        summary,
        style: const TextStyle(color: dreamMint, fontWeight: FontWeight.w600),
      ),
      const SizedBox(height: 10),
      const Text('所有成员都会失去访问权限。频道、聊天记录、附件和成员记录都会被删除，无法恢复。'),
      const SizedBox(height: 16),
      Text('请完整输入服务器名称「$name」确认。', style: spaceCaption),
      const SizedBox(height: 8),
      TextField(
        key: const Key('space_delete_name'),
        autofocus: true,
        autocorrect: false,
        enableSuggestions: false,
        onChanged: (s) => change(() => typed = s),
        decoration: const InputDecoration(labelText: '服务器名称'),
      ),
    ],
    save: () async {
      await client.deleteSpace(typed);
      return true;
    },
  );
  if (result == true && context.mounted) {
    showSpaceNotice(context, '已删除「$name」');
  }
  return result ?? false;
}

Widget _passwordInput({
  required String label,
  required ValueChanged<String> change,
  VoidCallback? submit,
}) => _SpacePassword(label:label,onChanged:change,onSubmit:submit);

class _SpacePassword extends StatefulWidget{
  const _SpacePassword({required this.label,required this.onChanged,this.onSubmit});
  final String label;
  final ValueChanged<String> onChanged;
  final VoidCallback? onSubmit;
  @override State<_SpacePassword> createState()=>_SpacePasswordState();
}
class _SpacePasswordState extends State<_SpacePassword> {
 bool hidden=true;
 @override Widget build(BuildContext context)=>TextField(
  key: const Key('space_password'),
  autofocus: widget.onSubmit != null,
  obscureText: hidden,
  enableSuggestions: false,
  autocorrect: false,
  enableIMEPersonalizedLearning: false,
  maxLength: 64,
  onChanged: widget.onChanged,
  onSubmitted: widget.onSubmit == null ? null : (_) => widget.onSubmit!(),
  decoration: InputDecoration(
    prefixIcon: const Icon(Icons.lock_outline_rounded),
    labelText: widget.label,
    suffixIcon:SecretToggle(hidden:hidden,toggle:()=>setState(()=>hidden=!hidden)),
    counterText: '',
  ),
);
}

Future<SpaceDetail?> unlockSpaceChannel(
  BuildContext context,
  SpaceClient client,
  VoiceChannel c,
) {
  String password = '';
  return showSpaceEditor<SpaceDetail>(
    context,
    title: '进入「${c.name}」',
    submitLabel: '解锁频道',
    fields: (change, submit) => [
      _passwordInput(
        label: '频道密码',
        change: (s) => password = s,
        submit: submit,
      ),
      const SizedBox(height: 10),
      const Text('此密码只用于解锁该频道。解锁后可直接查看历史消息。', style: spaceCaption),
    ],
    save: () {
      if (password.trim().isEmpty) throw const FormatException('请输入频道密码');
      return client.channel('unlock', channelId: c.id, password: password);
    },
  );
}

/// Omitted, empty and non-empty passwords are three different operations.
class _PasswordEdit {
  _PasswordEdit(this.locked);
  final bool locked;
  bool clear = false;
  String _value = '';
  String? get value => clear
      ? ''
      : _value.isEmpty
      ? null
      : _value;
  List<Widget> fields(StateSetter change, {required bool server}) => [
    if (!clear)
      _passwordInput(
        label: locked
            ? '新密码，留空保留原密码'
            : server
            ? '加入服务器的密码（可选）'
            : '频道密码（可选）',
        change: (s) => _value = s,
      ),
    if (locked)
      CheckboxListTile(
        value: clear,
        contentPadding: EdgeInsets.zero,
        title: const Text('取消密码保护', style: TextStyle(fontSize: 14)),
        onChanged: (v) => change(() {
          clear = v ?? false;
          _value = '';
        }),
      ),
    const SizedBox(height: 6),
    Text(
      server ? '仅新加入时验证，现有成员不受影响。' : '单独验证频道密码。更换后其他成员需重新解锁。',
      style: spaceCaption,
    ),
    const SizedBox(height: 20),
  ];
}

const _levels = {
  'member': '所有成员',
  'admin': '管理员和房主',
  'owner': '仅房主',
  'roles': '指定身份和房主',
};

Widget _rule(
  String label,
  String value,
  ValueChanged<String> onChanged, {
  bool allowRoles = false,
  bool allowOwner = true,
}) {
  return DropdownButtonFormField<String>(
    key: ValueKey(label),
    initialValue: value,
    isExpanded: true,
    decoration: InputDecoration(labelText: label),
    items: [
      for (final item in _levels.entries)
        if ((item.key != 'roles' || allowRoles) &&
            (item.key != 'owner' || allowOwner))
          DropdownMenuItem(
            value: item.key,
            child: Text(item.value, overflow: TextOverflow.ellipsis),
          ),
    ],
    onChanged: (next) {
      if (next != null) onChanged(next);
    },
  );
}

Widget _identityChips(
  List<String> options,
  Set<String> selected,
  StateSetter change,
) {
  return Wrap(
    spacing: 7,
    runSpacing: 4,
    children: [
      for (final role in options)
        FilterChip(
          selected: selected.contains(role),
          label: Text(role),
          onSelected: (active) => change(() {
            if (active) {
              selected.add(role);
            } else {
              selected.remove(role);
            }
          }),
        ),
    ],
  );
}

Future<SpaceDetail?> editSpaceServer(
  BuildContext context,
  SpaceClient client,
  SpaceDetail data,
) {
  String invite = data.inviteRole;
  final password = _PasswordEdit(data.locked);
  final roles = data.roles.toSet();
  String name = '';
  String? error;
  return showSpaceEditor<SpaceDetail>(
    context,
    title: '服务器设置与身份',
    fields: (change, submit) {
      bool add() {
        change(() {
        final role = name.trim();
        if (role.isEmpty) {
          error = '请先输入身份名';
          return;
        }
        if (roles.length >= 24) {
          error = '最多设置 24 个身份';
          return;
        }
        if (roles.any((r) => r.toLowerCase() == role.toLowerCase())) {
          error = '已存在同名身份';
          return;
        }
        error = null;
        roles.add(role);
        name = '';
        });
        return error==null;
      }
      return [
        ...password.fields(change, server: true),
        _rule('谁可以查看并分享加入 ID', invite, (v) => change(() => invite = v)),
        const SizedBox(height: 8),
        const Text('缩小邀请范围时会更换加入 ID，原邀请将失效。', style: spaceCaption),
        const Divider(height: 30, color: nightLine),
        const Text(
          '自定义身份',
          style: TextStyle(fontWeight: FontWeight.w700, fontSize: 16),
        ),
        const SizedBox(height: 6),
        const Text(
          '保存后，在成员菜单分配身份。移除身份会取消所有人的该身份，仍被频道使用的身份无法移除。',
          style: spaceCaption,
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 6,
          runSpacing: 4,
          children: [
            for (final role in roles)
              InputChip(
                label: Text(role),
                deleteButtonTooltipMessage: '移除 $role',
                onDeleted: () => change(() => roles.remove(role)),
              ),
          ],
        ),
        const SizedBox(height: 10),
        _RoleEditor(error:error,onChanged:(s)=>name=s,onAdd:add),
      ];
    },
    save: () {
      if (name.trim().isNotEmpty) {
        throw const FormatException('新身份还没添加，请点「添加」或清空输入框。');
      }
      return client.settings(
        password: password.value,
        inviteRole: invite != data.inviteRole ? invite : null,
        roles:
            roles.length != data.roles.length || !roles.containsAll(data.roles)
            ? roles.toList()
            : null,
      );
    },
  );
}

/// Keep the controller and focus alive until the dialog's reverse animation
/// disposes this field. The Navigator completes the route result earlier.
class _RoleEditor extends StatefulWidget {
  const _RoleEditor({required this.error,required this.onChanged,required this.onAdd});
  final String? error;
  final ValueChanged<String> onChanged;
  final bool Function() onAdd;
  @override State<_RoleEditor> createState()=>_RoleEditorState();
}

class _RoleEditorState extends State<_RoleEditor>{
  final _input=TextEditingController();
  final _focus=FocusNode();
  @override void dispose(){
    _input.dispose();
    _focus.dispose();
    super.dispose();
  }
  void _add(){
    if(!_input.value.composing.isCollapsed) return;
    if(widget.onAdd()) _input.clear();
    _focus.requestFocus();
  }
  @override Widget build(BuildContext context)=>Row(children:[
    Expanded(child:TextField(
      key:const ValueKey('role-name-0'),controller:_input,focusNode:_focus,maxLength:24,
      decoration:InputDecoration(labelText:'新身份名称',hintText:'例如  固定队',errorText:widget.error,counterText:''),
      onChanged:widget.onChanged,onEditingComplete:(){},onSubmitted:(_)=>_add(),
    )),
    TextButton(onPressed:_add,child:const Text('添加')),
  ]);
}

Future<SpaceDetail?> editSpaceChannel(
  BuildContext context,
  SpaceClient client,
  SpaceDetail data,
  VoiceChannel? channel,
  String? kind,
) {
  final creating = channel == null;
  final text = (channel?.kind ?? kind) == 'text';
  final type = text ? '文字频道' : '语音频道';
  String name = channel?.name ?? '';
  final password = _PasswordEdit(channel?.locked == true);
  String access = channel?.access ?? 'member',
      write = channel?.writeAccess ?? 'member';
  final roles = channel?.roles.toSet() ?? <String>{};
  final writers = channel?.writeRoles.toSet() ?? <String>{};
  return showSpaceEditor<SpaceDetail>(
    context,
    title: creating ? '新建$type' : '$type设置',
    submitLabel: creating ? '创建频道' : '保存',
    fields: (change, submit) => [
      TextFormField(
        key: const Key('space_channel_name'),
        initialValue: name,
        autofocus: creating,
        maxLength: 40,
        onChanged: (value) => name = value,
        onFieldSubmitted: (_) => submit(),
        decoration: InputDecoration(
          labelText: '频道名称',
          prefixIcon: Icon(text ? Icons.tag_rounded : Icons.volume_up_rounded),
          hintText: text ? '例如  每周公告' : '例如  排位小队',
        ),
      ),
      ...password.fields(change, server: false),
      _rule(
        '谁可以进入',
        access,
        (v) => change(() => access = v),
        allowOwner: data.owner,
        allowRoles: data.roles.isNotEmpty,
      ),
      if (access == 'roles') _identityChips(data.roles, roles, change),
      const SizedBox(height: 18),
      _rule(
        text ? '谁可以发消息' : '谁可以开麦',
        write,
        (v) => change(() => write = v),
        allowOwner: data.owner,
        allowRoles: data.roles.isNotEmpty,
      ),
      if (write == 'roles') _identityChips(data.roles, writers, change),
      const SizedBox(height: 10),
      Text(
        data.roles.isEmpty
            ? '只有能进入频道的成员才可以发言。房主可在服务器设置中添加自定义身份。'
            : '指定身份时，满足其中一个身份即可。只有能进入频道的成员才可以发言。',
        style: spaceCaption,
      ),
    ],
    save: () {
      if (name.trim().isEmpty) throw const FormatException('请输入频道名称');
      if ((access == 'roles' && roles.isEmpty) ||
          (write == 'roles' && writers.isEmpty)) {
        throw const FormatException('请为每项指定身份的权限选中至少一个身份。');
      }
      return client.channel(
        creating ? 'create' : 'settings',
        name: name.trim(),
        channelId: channel?.id,
        kind: creating ? kind : null,
        password: password.value,
        access: access,
        roles: access == 'roles' ? roles.toList() : null,
        writeAccess: write,
        writeRoles: write == 'roles' ? writers.toList() : null,
      );
    },
  );
}

Future<SpaceDetail?> assignSpaceRoles(
  BuildContext context,
  SpaceClient client,
  SpaceDetail data,
  SpaceMember person,
) {
  final selected = person.roles.toSet();
  return showSpaceEditor<SpaceDetail>(
    context,
    title: '为 ${person.name} 分配身份',
    fields: (change, submit) => [
      const Text('可以同时拥有多个身份。取消勾选后，该成员会失去该身份赋予的权限。', style: spaceCaption),
      const SizedBox(height: 12),
      _identityChips(data.roles, selected, change),
    ],
    save: () => client.member(person.id, 'roles', roles: selected.toList()),
  );
}
