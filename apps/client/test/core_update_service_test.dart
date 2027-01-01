import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:tuomeng/core/api_client.dart';
import 'package:tuomeng/core/livekit_adapter.dart';
import 'package:tuomeng/core/lobby_controller.dart';
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/core/profile_store.dart';
import 'package:tuomeng/core/room_controller.dart';
import 'package:tuomeng/core/update_service.dart';
import 'package:tuomeng/features/home/home_page.dart';
import 'package:tuomeng/features/settings/settings_page.dart';
import 'package:tuomeng/features/update/startup_update.dart';
import 'package:tuomeng/platform/platform_bridge.dart';
import 'package:tuomeng/platform/update_preflight.dart';

class _TestUpdateBridge extends FallbackPlatformBridge implements UpdatePreflight {
  _TestUpdateBridge(this.storageDir) : super(profileId: 'update-test');

  final String storageDir;
  PlatformUpdateRequest? triggeredRequest;
  int triggers = 0;
  bool launchSucceeds = true;
  String? permissionError;
  int? freeSpace;
  Future<void> Function(String path)? beforeInstall;
  @override
  Future<int?> updateFreeBytes(String directory) async => freeSpace;
  @override
  Future<String?> prepareVerifiedInstaller(String path) async {
    await beforeInstall?.call(path);
    return permissionError;
  }
  PlatformUpdateKind kind = PlatformUpdateKind.windowsInnoInstaller;

  @override
  String get updatePlatformKey => switch (kind) {
    PlatformUpdateKind.iosTestFlight => 'ios',
    PlatformUpdateKind.androidApk => 'android-universal',
    _ => 'windows-x64',
  };

  @override
  PlatformUpdateKind get supportedUpdateKind => kind;

  @override
  Future<String> getProfileStorageDirectory() async => storageDir;

  @override
  Future<PlatformUpdateTriggerResult> triggerPlatformUpdate(
    PlatformUpdateRequest request,
  ) async {
    triggeredRequest = request;
    triggers++;
    return PlatformUpdateTriggerResult(
      launched: launchSucceeds,
      requiresAppExit: true,
      message: '已启动模拟安装器',
    );
  }
}

class _ConnectedRoom extends VoiceRoomController {
  _ConnectedRoom(PlatformBridge bridge, String endpoint)
    : super(
        platformBridge: bridge,
        profileStore: InMemoryProfileStore(
          UserProfileSettings(clientId: 'update-room', serverUrl: endpoint),
        ),
        apiClient: TuoMengApiClient(),
        liveKitAdapter: RealLiveKitAdapter(),
      );

  @override
  bool get isInRoom => true;

  @override
  bool get isInActiveCall => true;

  @override
  RoomConnectionPhase get connectionPhase => RoomConnectionPhase.connected;
}

void main() {
  group('TuoMengUpdateService Ed25519 + SHA-256 verification & safety', () {
    late SimpleKeyPair keyPair;
    late String rawPubKeyBase64;
    late String spkiPubKeyBase64;
    late Uint8List installerBytes;
    late String installerSha256;
    late String installerSigBase64;
    late Uint8List manifestBytes;
    late String manifestSigBase64;

    const endpoint = 'https://voice.example.com/dreamlink';
    late _TestUpdateBridge bridge;
    late List<Uri> requests;
    late int exits;
    late bool busy;

    Future<void> signPlatform(
      Map<String, Object?> entry, {
      String channel = 'test',
    }) async {
      manifestBytes = utf8.encode(
        jsonEncode({
          'schemaVersion': 1,
          'channel': channel,
          'platforms': {bridge.updatePlatformKey: entry},
        }),
      );
      manifestSigBase64 = base64Encode(
        (await Ed25519().sign(manifestBytes, keyPair: keyPair)).bytes,
      );
    }

    TuoMengUpdateService updates({
      void Function()? onDownload,
      Future<void>? beforeManifest,
      bool offline = false,
    }) {
      final service = TuoMengUpdateService(
        bridge: bridge,
        isInActiveCall: () => busy,
        onExitForUpdate: () => exits++,
        channel: 'test',
        publicKeyBase64: rawPubKeyBase64,
        currentBuildNumberOverride: 1,
        currentVersionOverride: '0.1.0',
        httpClient: MockClient((request) async {
          requests.add(request.url);
          if (offline) throw const SocketException('offline');
          if (request.url.path.endsWith('/manifest')) {
            if (beforeManifest != null) await beforeManifest;
            return http.Response.bytes(
              manifestBytes,
              200,
              headers: {'x-tuomeng-manifest-signature': manifestSigBase64},
            );
          }
          onDownload?.call();
          return http.Response.bytes(installerBytes, 200);
        }),
      );
      addTearDown(service.dispose);
      return service;
    }

    setUp(() async {
      final dir = await Directory.systemTemp.createTemp('tuomeng_update_');
      bridge = _TestUpdateBridge(dir.path);
      requests = [];
      busy = false;
      exits = 0;
      addTearDown(() async {
        await bridge.dispose();
        await dir.delete(recursive: true);
      });
      final ed = Ed25519();
      keyPair = await ed.newKeyPair();
      final pubKey = await keyPair.extractPublicKey();
      rawPubKeyBase64 = base64Encode(pubKey.bytes);
      final spkiPrefix = <int>[
        0x30,
        0x2A,
        0x30,
        0x05,
        0x06,
        0x03,
        0x2B,
        0x65,
        0x70,
        0x03,
        0x21,
        0x00,
      ];
      spkiPubKeyBase64 = base64Encode(<int>[...spkiPrefix, ...pubKey.bytes]);

      installerBytes = Uint8List.fromList(
        utf8.encode('FAKE-TUOMENG-SETUP-EXE-0.1.1'),
      );
      installerSha256 = TuoMengUpdateService.computeSha256Hex(installerBytes);
      final fileSig = await ed.sign(installerBytes, keyPair: keyPair);
      installerSigBase64 = base64Encode(fileSig.bytes);

      final manifestObj = <String, Object?>{
        'schemaVersion': 1,
        'channel': 'test',
        'generatedAt': '2026-12-30T08:00:00.000Z',
        'platforms': <String, Object?>{
          'windows-x64': <String, Object?>{
            'version': '0.1.1',
            'buildNumber': 2,
            'minSupportedBuild': 1,
            'mandatory': false,
            'notes': '支持双版本覆盖升级测试',
            'url':
                '/api/v1/updates/downloads/test/TuoMeng-0.1.1-windows-x64-setup.exe',
            'sha256': installerSha256,
            'sizeBytes': installerBytes.length,
            'fileSignatureEd25519': installerSigBase64,
            'installerType': 'inno-setup',
          },
        },
      };
      manifestBytes = Uint8List.fromList(utf8.encode(jsonEncode(manifestObj)));
      final mSig = await ed.sign(manifestBytes, keyPair: keyPair);
      manifestSigBase64 = base64Encode(mSig.bytes);
    });

    test('mandatory and unsupported clients cannot dismiss a signed release', () async {
      for (final (mandatory, minimum) in [(false,1), (true,1), (false,2)]) {
        final entry = jsonDecode(utf8.decode(manifestBytes))['platforms']['windows-x64'];
        await signPlatform({...Map<String,Object?>.from(entry), 'mandatory':mandatory, 'minSupportedBuild':minimum});
        final snapshot = await updates().checkForUpdates(serverUrl:endpoint);
        expect(snapshot.requiresUpdate, mandatory || minimum > 1);
        expect(snapshot.shouldPrompt(2), mandatory || minimum > 1);
        expect(snapshot.shouldPrompt(1), isTrue);
      }
    });

    test('Android preflight keeps the call, reuses a signed APK, checks again after permission', () async {
      busy = true;
      bridge.kind = PlatformUpdateKind.androidApk;
      await signPlatform({
        'version': '0.1.1', 'buildNumber': 2, 'url':'/example.apk',
        'sha256':installerSha256, 'sizeBytes':installerBytes.length, 'fileSignatureEd25519':installerSigBase64,
      });
      final service = updates();
      await service.checkForUpdates(serverUrl:endpoint);
      var leaves = 0;
      Future<UpdateStateSnapshot> install() => service.downloadAndInstallUpdate(
        serverUrl:endpoint,
        leaveCallAfterVerification: () async { ++leaves; busy = false; },
      );
      bridge.freeSpace = 1;
      expect((await install()).phase, UpdateCheckPhase.error);
      expect(requests, hasLength(1));
      bridge.freeSpace = 100000;
      bridge.permissionError = '未授权';
      expect((await install()).message, '未授权');
      expect(leaves, 0);
      expect(requests, hasLength(2));
      bridge.permissionError = null;
      bridge.beforeInstall = (path) async {await File(path).writeAsString('damaged');};
      expect((await install()).phase, UpdateCheckPhase.error);
      expect(leaves, 0);
      expect(requests, hasLength(2));
      bridge.beforeInstall = null;
      await install();
      expect(requests, hasLength(3));
      expect(leaves, 1);
      expect(bridge.triggers, 1);
    });

    test(
      'automatic Windows update retains the service subpath and exits once after launch',
      () async {
        final service = updates();
        final results = await Future.wait([
          service.checkForUpdates(
            serverUrl: '$endpoint/',
            autoInstallIfIdle: true,
          ),
          service.checkForUpdates(serverUrl: endpoint, autoInstallIfIdle: true),
        ]);
        expect(requests.map((uri) => uri.path), [
          '/dreamlink/api/v1/updates/manifest',
          '/dreamlink/api/v1/updates/downloads/test/TuoMeng-0.1.1-windows-x64-setup.exe',
        ]);
        expect(results.first.requiresAppExit, isTrue);
        expect(bridge.triggeredRequest?.silent, isTrue);
        expect(bridge.triggers, 1);
        expect(exits, 1);
      },
    );

    test(
      'one click is enough and a failed installer never closes the app',
      () async {
        bridge.launchSucceeds = false;
        final service = updates();
        await service.checkForUpdates(serverUrl: endpoint);
        final failed = await service.downloadAndInstallUpdate(
          serverUrl: endpoint,
          silent: true,
        );
        expect(failed.phase, UpdateCheckPhase.error);
        expect(failed.requiresAppExit, isFalse);
        expect(exits, 0);
        bridge.launchSucceeds = true;
        await Future.wait([
          service.downloadAndInstallUpdate(serverUrl: endpoint, silent: true),
          service.downloadAndInstallUpdate(serverUrl: endpoint, silent: true),
        ]);
        expect(bridge.triggers, 2);
        expect(exits, 1);
      },
    );

    test(
      'connecting during download or verification cancels automatic installation',
      () async {
        for (final phase in [
          UpdateCheckPhase.downloading,
          UpdateCheckPhase.verifying,
        ]) {
          busy = false;
          final service = updates(
            onDownload: () {
              if (phase == UpdateCheckPhase.downloading) busy = true;
            },
          );
          service.addListener(() {
            if (phase == UpdateCheckPhase.verifying &&
                service.state.phase == phase) {
              busy = true;
            }
          });
          final result = await service.checkForUpdates(
            serverUrl: endpoint,
            autoInstallIfIdle: true,
          );
          expect(result.phase, UpdateCheckPhase.blockedInCall);
          expect(bridge.triggers, 0);
          expect(exits, 0);
          expect(Directory('${bridge.storageDir}/updates').listSync(), isEmpty);
        }
      },
    );

    test(
      'Android and iOS never launch native installation or external links automatically',
      () async {
        for (final kind in [
          PlatformUpdateKind.androidApk,
          PlatformUpdateKind.iosTestFlight,
        ]) {
          bridge.kind = kind;
          await signPlatform({'version': '0.1.1', 'buildNumber': 2});
          final service = updates();
          expect(service.supportsAutoInstall, isFalse);
          final result = await service.checkForUpdates(
            serverUrl: endpoint,
            autoInstallIfIdle: true,
          );
          expect(result.phase, UpdateCheckPhase.available);
          expect(bridge.triggers, 0);
          expect(exits, 0);
        }
        expect(requests, hasLength(2));
      },
    );

    test(
      'signed wrong-channel and retired ZIP releases are never offered',
      () async {
        final service = updates();
        for (final channel in ['stable', 'test']) {
          await signPlatform({
            'version': '0.1.1',
            'buildNumber': 2,
            'installerType': channel == 'test' ? 'portable-zip' : 'inno-setup',
            'url': channel == 'test'
                ? '/old.zip'
                : '/TuoMeng-0.1.1-windows-x64-setup.exe',
          }, channel: channel);
          final result = await service.checkForUpdates(serverUrl: endpoint);
          expect(result.phase, UpdateCheckPhase.error);
          expect(result.hasAvailableUpdate, isFalse);
        }
        expect(bridge.triggers, 0);
      },
    );

    test(
      'only the running Windows version installer cache is removed on startup',
      () async {
        PackageInfo.setMockInitialValues(
          appName: '托梦',
          packageName: 'tuomeng',
          version: '0.2.3',
          buildNumber: '6',
          buildSignature: '',
        );
        final folder = await Directory('${bridge.storageDir}/updates').create();
        const installed = 'TuoMeng-0.2.3-windows-x64-setup.exe';
        const untouched = [
          '$installed.part',
          'TuoMeng-0.2.4-windows-x64-setup.exe',
          'profile.json',
        ];
        for (final name in [installed, ...untouched]) {
          await File('${folder.path}/$name').writeAsString('test');
        }
        final service = TuoMengUpdateService(
          bridge: bridge,
          isInActiveCall: () => false,
        );
        addTearDown(service.dispose);
        await service.ensurePackageInfoLoaded();
        expect(
          folder.listSync().map((file) => file.uri.pathSegments.last),
          unorderedEquals(untouched),
        );
      },
    );

    for (final (offline, typing) in [
      (false, false),
      (true, false),
      (false, true),
    ]) {
      testWidgets(
        'login checks once without interrupting offline=$offline typing=$typing',
        (tester) async {
          final response = Completer<void>();
          final service = updates(
            offline: offline,
            beforeManifest: response.future,
          );
          final room = VoiceRoomController(
            platformBridge: bridge,
            profileStore: InMemoryProfileStore(
              const UserProfileSettings(
                clientId: 'update-test',
                serverUrl: endpoint,
              ),
            ),
            apiClient: TuoMengApiClient(),
            liveKitAdapter: RealLiveKitAdapter(),
          );
          addTearDown(room.dispose);
          await room.initialize();
          final lobby = LobbyController(room)
            ..ready = true
            ..endpoint = endpoint
            ..local = true
            ..beta = true;
          addTearDown(lobby.dispose);
          Widget app() => MaterialApp(
            home: StartupUpdateGate(
              roomController: room,
              lobby: lobby,
              updateService: service,
              child: HomePage(
                controller: room,
                lobby: lobby,
                updateService: service,
              ),
            ),
          );
          await tester.pumpWidget(app());
          await tester.pump();
          final nickname = find.byKey(const Key('nickname_field'));
          expect(nickname, findsOneWidget);
          if (typing) await tester.enterText(nickname, '好友');
          response.complete();
          await tester.pumpAndSettle();
          expect(room.settings.autoUpdateWhenIdle, isFalse);
          expect(
            find.text('立即更新并重启'),
            offline || typing ? findsNothing : findsOneWidget,
          );
          if (!offline && !typing) {
            await tester.tap(find.text('以后启动时自动更新'));
            await tester.pumpAndSettle();
            expect(room.settings.autoUpdateWhenIdle, isTrue);
            await tester.tap(find.text('稍后更新'));
            await tester.pumpAndSettle();
          }
          await tester.pumpWidget(app());
          await tester.pumpAndSettle();
          expect(requests, hasLength(1));
          expect(find.byType(AlertDialog), findsNothing);
          expect(bridge.triggers, 0);
          await tester.pumpWidget(const SizedBox());
        },
      );
    }

    test(
      'verifies valid raw-32 and SPKI-44 Ed25519 keys, downloads and launches installer',
      () async {
        final tempDir = await Directory.systemTemp.createTemp(
          'tuomeng_upd_ok_',
        );
        addTearDown(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        // 验证兼容 44 字节 SPKI 公钥
        expect(
          TuoMengUpdateService.tryParseEd25519PublicKey(spkiPubKeyBase64),
          isNotNull,
        );

        final bridge = _TestUpdateBridge(tempDir.path);
        final mockHttp = MockClient((request) async {
          if (request.url.path == '/api/v1/updates/manifest') {
            return http.Response.bytes(
              manifestBytes,
              200,
              headers: <String, String>{
                'content-type': 'application/json',
                'x-tuomeng-manifest-signature': manifestSigBase64,
              },
            );
          }
          if (request.url.path ==
              '/api/v1/updates/downloads/test/TuoMeng-0.1.1-windows-x64-setup.exe') {
            return http.Response.bytes(installerBytes, 200);
          }
          return http.Response('not found', 404);
        });

        final service = TuoMengUpdateService(
          bridge: bridge,
          isInActiveCall: () => false,
          httpClient: mockHttp,
          publicKeyBase64: rawPubKeyBase64,
          channel: 'test',
          currentVersionOverride: '0.1.0',
          currentBuildNumberOverride: 1,
        );

        final checked = await service.checkForUpdates(
          serverUrl: 'http://127.0.0.1:8780',
        );
        expect(checked.phase, UpdateCheckPhase.available);
        expect(checked.availableRelease?.version, '0.1.1');
        expect(checked.availableRelease?.buildNumber, 2);

        final installed = await service.downloadAndInstallUpdate(
          serverUrl: 'http://127.0.0.1:8780',
        );
        expect(installed.phase, UpdateCheckPhase.readyToInstall);
        expect(installed.requiresAppExit, isTrue);
        expect(bridge.triggeredRequest, isNotNull);
        expect(
          bridge.triggeredRequest!.verifiedInstallerPath,
          endsWith('TuoMeng-0.1.1-windows-x64-setup.exe'),
        );
      },
    );

    test(
      'rejects tampered manifest bytes and wrong public key without crashing',
      () async {
        final tempDir = await Directory.systemTemp.createTemp(
          'tuomeng_upd_tamper_',
        );
        addTearDown(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        final tamperedBytes = Uint8List.fromList(<int>[...manifestBytes, 0x20]);
        final bridge = _TestUpdateBridge(tempDir.path);
        final mockHttp = MockClient((request) async {
          return http.Response.bytes(
            tamperedBytes,
            200,
            headers: <String, String>{
              'x-tuomeng-manifest-signature': manifestSigBase64,
            },
          );
        });

        final service = TuoMengUpdateService(
          bridge: bridge,
          isInActiveCall: () => false,
          httpClient: mockHttp,
          publicKeyBase64: rawPubKeyBase64,
          channel: 'test',
          currentVersionOverride: '0.1.0',
          currentBuildNumberOverride: 1,
        );

        final snap = await service.checkForUpdates(
          serverUrl: 'http://127.0.0.1:8780',
        );
        expect(snap.phase, UpdateCheckPhase.error);
        expect(snap.hasAvailableUpdate, isFalse);

        // 错误公钥也必须拒绝
        final otherKey = await Ed25519().newKeyPair();
        final otherPubB64 = base64Encode(
          (await otherKey.extractPublicKey()).bytes,
        );
        final okManifestHttp = MockClient((_) async {
          return http.Response.bytes(
            manifestBytes,
            200,
            headers: <String, String>{
              'x-tuomeng-manifest-signature': manifestSigBase64,
            },
          );
        });
        final wrongKeyService = TuoMengUpdateService(
          bridge: bridge,
          isInActiveCall: () => false,
          httpClient: okManifestHttp,
          publicKeyBase64: otherPubB64,
          channel: 'test',
          currentVersionOverride: '0.1.0',
          currentBuildNumberOverride: 1,
        );
        final wrongSnap = await wrongKeyService.checkForUpdates(
          serverUrl: 'http://127.0.0.1:8780',
        );
        expect(wrongSnap.phase, UpdateCheckPhase.error);
        expect(wrongSnap.hasAvailableUpdate, isFalse);
      },
    );

    test(
      'deletes tampered installer file immediately and refuses installation',
      () async {
        final tempDir = await Directory.systemTemp.createTemp(
          'tuomeng_upd_badfile_',
        );
        addTearDown(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        final bridge = _TestUpdateBridge(tempDir.path);
        final mockHttp = MockClient((request) async {
          if (request.url.path == '/api/v1/updates/manifest') {
            return http.Response.bytes(
              manifestBytes,
              200,
              headers: <String, String>{
                'x-tuomeng-manifest-signature': manifestSigBase64,
              },
            );
          }
          // 返回被篡改的安装包内容
          return http.Response.bytes(utf8.encode('TAMPERED-BINARY'), 200);
        });

        final service = TuoMengUpdateService(
          bridge: bridge,
          isInActiveCall: () => false,
          httpClient: mockHttp,
          publicKeyBase64: rawPubKeyBase64,
          channel: 'test',
          currentVersionOverride: '0.1.0',
          currentBuildNumberOverride: 1,
        );

        await service.checkForUpdates(serverUrl: 'http://127.0.0.1:8780');
        final res = await service.downloadAndInstallUpdate(
          serverUrl: 'http://127.0.0.1:8780',
        );
        expect(res.phase, UpdateCheckPhase.error);
        expect(bridge.triggeredRequest, isNull);

        final expectedFile = File(
          '${tempDir.path}/updates/TuoMeng-0.1.1-windows-x64-setup.exe',
        );
        expect(await expectedFile.exists(), isFalse);
      },
    );

    testWidgets(
      'in-call settings allow checking, explain disconnect and allow postponing',
      (tester) async {
        busy = true;
        final room = _ConnectedRoom(bridge, endpoint);
        addTearDown(room.dispose);
        await room.initialize();
        final service = updates();
        await tester.pumpWidget(
          MaterialApp(
            home: SettingsPage(controller: room, updateService: service),
          ),
        );
        await tester.tap(find.text('更新'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('检查更新'));
        await tester.pumpAndSettle();
        expect(find.textContaining('校验通过后会自动断开'), findsOneWidget);
        final button = find.widgetWithText(FilledButton, '立即更新并重启');
        expect(tester.widget<FilledButton>(button).onPressed, isNotNull);
        await tester.tap(find.text('稍后更新'));
        await tester.pumpAndSettle();
        expect(requests, hasLength(1));
        expect(bridge.triggers, 0);
        expect(busy, isTrue);
        await tester.pumpWidget(const SizedBox());
      },
    );

    for (final android in [false, true]) {
      test(
        'explicit in-call update verifies before leaving and waits for disconnect (android=$android)',
        () async {
          busy = true;
          if (android) {
            bridge.kind = PlatformUpdateKind.androidApk;
            await signPlatform({
              'version': '0.1.1',
              'buildNumber': 2,
              'url': '/example.apk',
              'sha256': installerSha256,
              'sizeBytes': installerBytes.length,
              'fileSignatureEd25519': installerSigBase64,
            });
          }
          final service = updates();
          final checked = await service.checkForUpdates(
            serverUrl: endpoint,
            autoInstallIfIdle: true,
          );
          expect(checked.phase, UpdateCheckPhase.available);
          expect(requests, hasLength(1));
          final disconnect = Completer<void>();
          final leaving = Completer<void>();
          var leaves = 0;
          Future<UpdateStateSnapshot> install() =>
              service.downloadAndInstallUpdate(
                serverUrl: endpoint,
                silent: !android,
                leaveCallAfterVerification: () async {
                  leaves++;
                  leaving.complete();
                  await disconnect.future;
                  busy = false;
                },
              );
          final first = install();
          final second = install();
          await leaving.future.timeout(const Duration(seconds: 5));
          expect(service.state.phase, UpdateCheckPhase.installing);
          expect(requests, hasLength(2));
          final verified = Directory(
            '${bridge.storageDir}/updates',
          ).listSync().single;
          expect(verified.path, endsWith(android ? '.apk' : '.exe'));
          expect(bridge.triggers, 0);
          expect(exits, 0);
          disconnect.complete();
          await Future.wait([first, second]);
          expect(leaves, 1);
          expect(bridge.triggers, 1);
          expect(bridge.triggeredRequest!.silent, !android);
          expect(exits, android ? 0 : 1);
        },
      );
    }

    test(
      'invalid or cancelled in-call download never leaves or installs',
      () async {
        busy = true;
        for (final reason in ['badFile', 'offline', 'cancel']) {
          var leaves = 0;
          var allowed = true;
          final service = updates(
            onDownload: () {
              if (reason == 'badFile') installerBytes[0] ^= 1;
              if (reason == 'offline') throw const SocketException('offline');
            },
          );
          service.addListener(() {
            if (reason == 'cancel' &&
                service.state.phase == UpdateCheckPhase.verifying) {
              allowed = false;
            }
          });
          await service.checkForUpdates(serverUrl: endpoint);
          final result = await service.downloadAndInstallUpdate(
            serverUrl: endpoint,
            canContinue: () => allowed,
            leaveCallAfterVerification: () async {
              leaves++;
            },
          );
          if (reason == 'badFile') installerBytes[0] ^= 1;
          expect(
            result.phase,
            reason == 'cancel'
                ? UpdateCheckPhase.blockedInCall
                : UpdateCheckPhase.error,
          );
          expect(leaves, 0);
          expect(bridge.triggers, 0);
          expect(Directory('${bridge.storageDir}/updates').listSync(), isEmpty);
        }
      },
    );

    test('failed disconnect or new call aborts install', () async {
      busy = true;
      for (final fail in [true, false]) {
        final service = updates();
        await service.checkForUpdates(serverUrl: endpoint);
        final result = await service.downloadAndInstallUpdate(
          serverUrl: endpoint,
          leaveCallAfterVerification: () async {
            if (fail) throw StateError('could not leave');
            // A new room has started while the old one was disconnecting.
            busy = true;
          },
        );
        expect(
          result.phase,
          fail ? UpdateCheckPhase.error : UpdateCheckPhase.blockedInCall,
        );
        expect(bridge.triggers, 0);
        expect(exits, 0);
        expect(Directory('${bridge.storageDir}/updates').listSync(), isEmpty);
      }
    });

    test(
      'without specific consent an active call blocks installation',
      () async {
        final tempDir = await Directory.systemTemp.createTemp(
          'tuomeng_upd_incall_',
        );
        addTearDown(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        final bridge = _TestUpdateBridge(tempDir.path);
        final mockHttp = MockClient((request) async {
          if (request.url.path == '/api/v1/updates/manifest') {
            return http.Response.bytes(
              manifestBytes,
              200,
              headers: <String, String>{
                'x-tuomeng-manifest-signature': manifestSigBase64,
              },
            );
          }
          return http.Response.bytes(installerBytes, 200);
        });

        final service = TuoMengUpdateService(
          bridge: bridge,
          isInActiveCall: () => true,
          httpClient: mockHttp,
          publicKeyBase64: rawPubKeyBase64,
          channel: 'test',
          currentVersionOverride: '0.1.0',
          currentBuildNumberOverride: 1,
        );

        final checked = await service.checkForUpdates(
          serverUrl: 'http://127.0.0.1:8780',
          autoInstallIfIdle: true,
        );
        expect(checked.phase, UpdateCheckPhase.available);
        expect(bridge.triggeredRequest, isNull);

        final blocked = await service.downloadAndInstallUpdate(
          serverUrl: 'http://127.0.0.1:8780',
        );
        expect(blocked.phase, UpdateCheckPhase.blockedInCall);
        expect(bridge.triggeredRequest, isNull);
      },
    );

    test(
      'blocks public cleartext http for update manifest and installer download URLs, while allowing LAN http',
      () async {
        final tempDir = await Directory.systemTemp.createTemp(
          'tuomeng_upd_tls_',
        );
        addTearDown(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        var networkHits = 0;
        final ed = Ed25519();
        final badDownloadManifestObj = <String, Object?>{
          'schemaVersion': 1,
          'channel': 'test',
          'generatedAt': '2026-12-30T08:00:00.000Z',
          'platforms': <String, Object?>{
            'windows-x64': <String, Object?>{
              'version': '0.1.1',
              'buildNumber': 2,
              'minSupportedBuild': 1,
              'mandatory': false,
              'notes': '测试公网明文下载地址拦截',
              'url':
                  'http://downloads.example.com/TuoMeng-0.1.1-windows-x64-setup.exe',
              'sha256': installerSha256,
              'sizeBytes': installerBytes.length,
              'fileSignatureEd25519': installerSigBase64,
              'installerType': 'inno-setup',
            },
          },
        };
        final badDownloadManifestBytes = Uint8List.fromList(
          utf8.encode(jsonEncode(badDownloadManifestObj)),
        );
        final badDownloadManifestSig = base64Encode(
          (await ed.sign(badDownloadManifestBytes, keyPair: keyPair)).bytes,
        );

        final bridge = _TestUpdateBridge(tempDir.path);
        final mockHttp = MockClient((request) async {
          networkHits++;
          if (request.url.path == '/api/v1/updates/manifest') {
            return http.Response.bytes(
              badDownloadManifestBytes,
              200,
              headers: <String, String>{
                'content-type': 'application/json',
                'x-tuomeng-manifest-signature': badDownloadManifestSig,
              },
            );
          }
          return http.Response('should never download public http', 500);
        });

        final service = TuoMengUpdateService(
          bridge: bridge,
          isInActiveCall: () => false,
          httpClient: mockHttp,
          publicKeyBase64: rawPubKeyBase64,
          channel: 'test',
          currentVersionOverride: '0.1.0',
          currentBuildNumberOverride: 1,
        );

        // 1. 公网明文 http 清单请求直接拦截，不发起网络请求
        final blockedManifest = await service.checkForUpdates(
          serverUrl: 'http://voice.example.com:8780',
        );
        expect(blockedManifest.phase, UpdateCheckPhase.error);
        expect(blockedManifest.message, contains('https://'));
        expect(networkHits, 0);

        // 2. 局域网 192.168.x.x 允许 http 检查更新，但清单若指向公网明文 http 下载地址，下载仍被拦截
        final lanManifest = await service.checkForUpdates(
          serverUrl: 'http://192.168.1.50:8780',
        );
        expect(lanManifest.phase, UpdateCheckPhase.available);
        expect(networkHits, 1);

        final blockedDownload = await service.downloadAndInstallUpdate(
          serverUrl: 'http://192.168.1.50:8780',
        );
        expect(blockedDownload.phase, UpdateCheckPhase.error);
        expect(blockedDownload.message, contains('https://'));
        expect(networkHits, 1);
        expect(bridge.triggeredRequest, isNull);
      },
    );
  });
}
