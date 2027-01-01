/// Android checks the actual route bound to this app before transferring an APK.
abstract interface class UpdateNetworkPolicy {
  Future<bool> isUpdateOnWifi();
}

/// Optional native checks that must complete before an active call is left.
abstract interface class UpdatePreflight {
  Future<int?> updateFreeBytes(String directory);
  Future<String?> prepareVerifiedInstaller(String path);
}
