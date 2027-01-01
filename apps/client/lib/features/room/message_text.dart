import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import '../dream_ui.dart' show dreamFonts,dreamActionFont;

/// A separate selection per post. Never include a nickname or an adjacent
/// message in Select All, even when messages from one author are grouped.
class MessageText extends StatefulWidget {
  const MessageText(this.text, {super.key, required this.style});
  final String text;
  final TextStyle style;

  @override
  State<MessageText> createState() => _MessageTextState();
}

class _MessageTextState extends State<MessageText> {
  final _selection = StaticSelectionContainerDelegate();
  ScrollPosition? _scroll;
  int? _pointer;
  Offset? _mouse;

  void _down(PointerDownEvent event) {
    if (event.kind != PointerDeviceKind.mouse ||
        event.buttons != kPrimaryMouseButton) {
      return;
    }
    _stop();
    _mouse = event.position;
    _pointer = event.pointer;
    _scroll = Scrollable.maybeOf(context)?.position;
    _scroll?.addListener(_rolled);
  }

  void _rolled() {
    // A wheel tick does not generate a pointer move. Wait for the list's new
    // transform, then move only the extent, leaving the text anchor intact.
    final pointer = _pointer;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _pointer != pointer || _mouse == null) return;
      _selection.dispatchSelectionEvent(
        SelectionEdgeUpdateEvent.forEnd(globalPosition: _mouse!),
      );
    });
  }

  void _stop([PointerEvent? event]) {
    if (event != null && event.pointer != _pointer) return;
    _scroll?.removeListener(_rolled);
    _scroll = null;
    _pointer = null;
    _mouse = null;
  }

  @override
  void dispose() {
    _stop();
    _selection.dispose();
    super.dispose();
  }

  Widget _menu(
    TextSelectionToolbarAnchors anchors,
    List<ContextMenuButtonItem> items,
    VoidCallback dismiss,
  ) {
    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: anchors,
      buttonItems: [
        ...items,
        ContextMenuButtonItem(
          label: '复制全文',
          onPressed: () {
            dismiss();
            Clipboard.setData(ClipboardData(text: widget.text));
          },
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final body=_selectable(context);
    if(!widget.text.contains('://'))return body;
    final urls=RegExp(r'https?://[^\s<>"，。！？、【】（）]+',caseSensitive:false)
      .allMatches(widget.text).map((m)=>Uri.tryParse(m[0]!))
      .whereType<Uri>().where((u)=>u.host.isNotEmpty&&u.userInfo.isEmpty).toSet();
    if(urls.isEmpty)return body;
    return Column(crossAxisAlignment:CrossAxisAlignment.start,children:[body,
      for(final uri in urls)
        TextButton.icon(style:TextButton.styleFrom(textStyle:const TextStyle(fontFamily:dreamActionFont,fontFamilyFallback:dreamFonts)),onPressed:()async{
          try{if(await launchUrl(uri,mode:LaunchMode.externalApplication))return;}catch(_){
            // The link is still selectable in the original message.
          }
          if(context.mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('浏览器无法打开，可复制消息中的链接。')));
        },icon:const Icon(Icons.open_in_new,size:15),label:Text(uri.host,maxLines:1,overflow:TextOverflow.ellipsis)),
    ]);
  }

  Widget _selectable(BuildContext context) {
    if (defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS) {
      return SelectableText(
        widget.text,
        style: widget.style,
        contextMenuBuilder: (_, state) => _menu(
          state.contextMenuAnchors,
          state.contextMenuButtonItems,
          state.hideToolbar,
        ),
      );
    }
    return Listener(
      onPointerDown: _down,
      onPointerMove: (event) {
        if (event.pointer == _pointer) _mouse = event.position;
      },
      onPointerCancel: _stop,
      onPointerUp: _stop,
      child: SelectionArea(
        contextMenuBuilder: (_, state) => _menu(
          state.contextMenuAnchors,
          state.contextMenuButtonItems,
          state.hideToolbar,
        ),
        child: SelectionContainer(
          delegate: _selection,
          child: Text(widget.text, style: widget.style),
        ),
      ),
    );
  }
}
