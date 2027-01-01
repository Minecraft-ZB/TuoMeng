import 'package:flutter/material.dart';
import '../dream_ui.dart';
import '../../core/space_client.dart';

const spaceCaption = TextStyle(fontSize: 12, color: starlight);
const spaceAccent = Color(0xff213c3c);

void showSpaceNotice(BuildContext context, String message) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));
}

Color memberNameColor(SpaceMember? member) => switch (member?.role) {
  'owner' => const Color(0xffffd492),
  'admin' => dreamLilac,
  _ => moonlight,
};
