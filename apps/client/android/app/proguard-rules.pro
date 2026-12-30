# Keep TuoMeng native bridge & foreground service classes intact under R8/ProGuard.
-keep class io.github.minecraftzb.tuomeng.** { *; }
-keep class org.webrtc.** { *; }
-keep class com.cloudwebrtc.webrtc.** { *; }
-keep class io.livekit.plugin.** { *; }
