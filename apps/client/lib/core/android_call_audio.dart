// LiveKit 2.16 marks its public Android session configuration experimental.
// Keep this SDK-specific configuration isolated from the call state machine.
// ignore_for_file: experimental_member_use

import 'dart:io' show Platform;

import 'package:livekit_client/livekit_client.dart' as lk;

/// The native call service owns focus and tracks phone interruptions.
/// Seed WebRTC and LiveKit together so they do not request focus a second
/// time when a remote track starts. Preserve the previous transport defaults.
Future<void> prepareAndroidCallAudio() async {
  if (!Platform.isAndroid) return;
  await initializeAndroidAudioSession();
}

/// Keep the order explicit: TuoMeng owns focus and routing before WebRTC can
/// open a stream or attach a remote participant.
Future<void> initializeAndroidAudioSession() async {
  // Set this before creating the first remote track. AudioSwitch would
  // otherwise switch a deliberately chosen speaker back to a headset.
  await lk.AudioManager.instance.setAudioSessionManagementMode(
    lk.AudioSessionManagementMode.manual,
  );
  await lk.LiveKitClient.initialize(
    enableWARP: false,
    zeroPlayoutDelay: false,
    enableFlexFec: false,
    initialAudioSessionOptions: const lk.AudioSessionOptions.communication(
      android: lk.AndroidAudioSessionConfiguration(
        manageAudioFocus: false,
        audioMode: lk.AndroidAudioMode.inCommunication,
        streamType: lk.AndroidAudioStreamType.voiceCall,
        usageType: lk.AndroidAudioAttributesUsageType.voiceCommunication,
        contentType: lk.AndroidAudioAttributesContentType.speech,
      ),
    ),
  );
}
