import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import '../models/app_activation.dart';
import 'auth_service.dart';
import 'keychain_service.dart';
import 'quota_service.dart';

class SlimPermissionResult {
  final bool allowed;
  final bool lockApp;
  final bool offlineBlocked;
  final String? reason;

  const SlimPermissionResult({
    required this.allowed,
    this.lockApp = false,
    this.offlineBlocked = false,
    this.reason,
  });
}

class _RemoteDocSnapshot {
  final bool reachable;
  final int statusCode;
  final Map<String, dynamic>? fields;

  const _RemoteDocSnapshot({
    required this.reachable,
    required this.statusCode,
    this.fields,
  });
}

class ActivationService {
  static final ActivationService _instance = ActivationService._internal();
  factory ActivationService() => _instance;
  ActivationService._internal();

  static const String projectId = 'appactivations-f47d0';
  static const String apiKey = 'AIzaSyBp4GOH_XBhYgqNbRW9RpeIjUhFX7soWA4';
  static const String appId = ClientActivation.currentAppId;

  ClientActivation? _currentActivation;
  ClientActivation? get currentActivation => _currentActivation;
  bool _hasVerifiedOnlineThisSession = false;
  bool get hasVerifiedOnlineThisSession => _hasVerifiedOnlineThisSession;

  String? _extractBlockReason(Map<String, dynamic>? fields, {bool checkGlobalLock = false}) {
    if (fields == null) return null;
    if (checkGlobalLock) {
      final globalBlocked = fields['slimming_disabled']?['booleanValue'] == true ||
          fields['maintenance_lock']?['booleanValue'] == true;
      if (globalBlocked) {
        return fields['maintenance_message']?['stringValue']?.toString().trim().isNotEmpty == true
            ? fields['maintenance_message']!['stringValue']!.toString().trim()
            : (fields['block_reason']?['stringValue']?.toString().trim().isNotEmpty == true
                ? fields['block_reason']!['stringValue']!.toString().trim()
                : 'Slimming service is temporarily paused by administrator.');
      }
      return null;
    }

    final isExplicitlyInactive = fields['is_active']?['booleanValue'] == false;
    final isBlockedFlag = fields['blocked']?['booleanValue'] == true ||
        fields['slimming_disabled']?['booleanValue'] == true;
    if (isExplicitlyInactive || isBlockedFlag) {
      final customReason = fields['block_reason']?['stringValue']?.toString().trim() ??
          fields['deactivation_reason']?['stringValue']?.toString().trim();
      return (customReason != null && customReason.isNotEmpty)
          ? customReason
          : 'Access suspended by administrator.';
    }
    return null;
  }

  Future<_RemoteDocSnapshot> _fetchDocSnapshot(HttpClient client, String docId) async {
    try {
      final uri = Uri.parse(
        'https://firestore.googleapis.com/v1/projects/$projectId/databases/(default)/documents/apps/$appId/clients/$docId?key=$apiKey',
      );
      final req = await client.getUrl(uri);
      final resp = await req.close();
      final body = await utf8.decoder.bind(resp).join();
      if (resp.statusCode == 200) {
        final doc = jsonDecode(body) as Map<String, dynamic>;
        return _RemoteDocSnapshot(
          reachable: true,
          statusCode: 200,
          fields: doc['fields'] as Map<String, dynamic>?,
        );
      }
      return _RemoteDocSnapshot(reachable: true, statusCode: resp.statusCode);
    } catch (_) {
      return const _RemoteDocSnapshot(reachable: false, statusCode: 0);
    }
  }

  String get currentPlatform {
    if (kIsWeb) return 'web';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isAndroid) return 'android';
    if (Platform.isWindows) return 'windows';
    if (Platform.isLinux) return 'linux';
    if (Platform.isIOS) return 'ios';
    return 'unknown';
  }

  /// Path to local persistent activation cache
  Future<File> _getConfigFile() async {
    Directory dir;
    try {
      dir = await getApplicationSupportDirectory();
    } catch (_) {
      try {
        dir = await getApplicationDocumentsDirectory();
      } catch (_) {
        dir = Directory.systemTemp;
      }
    }
    return File(p.join(dir.path, 'slim4k_activation_cache.json'));
  }

  /// Generates a unique, persistent client_id tied to hardware on Windows & Mac
  Future<String> _resolveHardwareClientId() async {
    if (!kIsWeb && Platform.isWindows) {
      try {
        final res = await Process.run('reg', [
          'query',
          r'HKLM\SOFTWARE\Microsoft\Cryptography',
          '/v',
          'MachineGuid',
        ]);
        if (res.exitCode == 0) {
          final out = res.stdout.toString();
          final match = RegExp(r'MachineGuid\s+REG_SZ\s+([A-Fa-f0-9\-]+)').firstMatch(out);
          if (match != null && match.group(1) != null) {
            final guid = match.group(1)!.trim().replaceAll('-', '').toLowerCase();
            return 'c_win_$guid';
          }
        }
      } catch (e) {
        debugPrint('Windows MachineGuid query error: $e');
      }
    } else if (!kIsWeb && Platform.isMacOS) {
      try {
        final res = await Process.run('ioreg', ['-rd1', '-c', 'IOPlatformExpertDevice']);
        if (res.exitCode == 0) {
          final out = res.stdout.toString();
          final match = RegExp(r'"IOPlatformUUID"\s*=\s*"([^"]+)"').firstMatch(out);
          if (match != null && match.group(1) != null) {
            final uuid = match.group(1)!.trim().replaceAll('-', '').toLowerCase();
            return 'c_mac_$uuid';
          }
        }
      } catch (e) {
        debugPrint('macOS IOPlatformUUID query error: $e');
      }
    }

    final rand = Random.secure();
    final randomHex = List.generate(8, (_) => rand.nextInt(16).toRadixString(16)).join();
    final timestamp = DateTime.now().millisecondsSinceEpoch.toRadixString(36);
    return 'c_${currentPlatform}_${randomHex}_$timestamp';
  }

  /// Loads locally persisted activation, or creates a new one (Keychain-resilient across reinstalls)
  Future<ClientActivation> loadOrCreateLocalActivation() async {
    // 1. Check hardware Keychain first for persistent device ID (survives app re-install)
    final keychainClientId = await KeychainService().getClientId();

    final file = await _getConfigFile();
    if (await file.exists()) {
      try {
        final content = await file.readAsString();
        final json = jsonDecode(content) as Map<String, dynamic>;
        final activation = ClientActivation.fromJson(json);
        if (activation.clientId.isNotEmpty) {
          // If keychain has an established id, prefer it to prevent divergence
          final resolvedId = (keychainClientId != null && keychainClientId.isNotEmpty)
              ? keychainClientId
              : activation.clientId;
          await KeychainService().setClientId(resolvedId);

          final updatedActivation = ClientActivation(
            appId: activation.appId,
            clientId: resolvedId,
            platform: activation.platform,
            isActive: activation.isActive,
            lastHeartbeat: activation.lastHeartbeat,
            firstRegisteredAt: activation.firstRegisteredAt,
            status: activation.status,
            deactivationReason: activation.deactivationReason,
          );
          _currentActivation = updatedActivation;
          return updatedActivation;
        }
      } catch (e) {
        debugPrint('Error loading cached activation: $e');
      }
    }

    // First time setup OR fresh re-installation:
    // If keychain already has a clientId, reuse it so quota & history restore!
    final clientId = (keychainClientId != null && keychainClientId.isNotEmpty)
        ? keychainClientId
        : await _resolveHardwareClientId();

    await KeychainService().setClientId(clientId);

    final now = DateTime.now();
    final newActivation = ClientActivation(
      appId: appId,
      clientId: clientId,
      platform: currentPlatform,
      isActive: true, // Default true as requested
      lastHeartbeat: now,
      firstRegisteredAt: now,
      status: ActivationStatus.checking,
    );

    await _saveLocalActivation(newActivation);
    _currentActivation = newActivation;
    return newActivation;
  }

  Future<void> _saveLocalActivation(ClientActivation activation) async {
    try {
      final file = await _getConfigFile();
      await file.parent.create(recursive: true);
      await file.writeAsString(jsonEncode(activation.toJson()));
    } catch (e) {
      debugPrint('Error saving local activation: $e');
    }
  }

  /// Verifies license and syncs daily heartbeat with Firestore
  Future<ClientActivation> verifyAndSync({bool forceOnline = false}) async {
    final activation = _currentActivation ?? await loadOrCreateLocalActivation();

    // Initialize QuotaService with persistent clientId
    Future.microtask(() => QuotaService().initialize(clientId: activation.clientId));

    try {
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 8);

      final user = AuthService().currentUser;
      final futures = <Future<_RemoteDocSnapshot>>[
        _fetchDocSnapshot(client, activation.clientId),
        _fetchDocSnapshot(client, 'global_pricing'),
        if (user != null && user.isValid)
          _fetchDocSnapshot(client, 'user_${AuthService.emailToDocId(user.email)}'),
      ];
      final snapshots = await Future.wait(futures);
      final clientSnap = snapshots[0];
      final globalSnap = snapshots[1];
      final userSnap = snapshots.length > 2 ? snapshots[2] : null;

      if (clientSnap.reachable || globalSnap.reachable) {
        _hasVerifiedOnlineThisSession = true;

        final blockReason = _extractBlockReason(globalSnap.fields, checkGlobalLock: true) ??
            _extractBlockReason(clientSnap.fields) ??
            _extractBlockReason(userSnap?.fields);

        if (blockReason != null) {
          activation.isActive = false;
          activation.status = ActivationStatus.deactivatedAdmin;
          activation.deactivationReason = blockReason;
          await _saveLocalActivation(activation);
          _currentActivation = activation;
          client.close();
          return activation;
        }

        if (clientSnap.statusCode == 404) {
          // Document doesn't exist yet on Firestore -> Register new client with is_active = true
          await _registerNewClientOnFirestore(client, activation);
        } else if (clientSnap.statusCode == 200) {
          // Client is active on Firestore -> update daily heartbeat to Firestore
          await _sendHeartbeatToFirestore(client, activation.clientId, DateTime.now());
        }

        activation.isActive = true;
        activation.lastHeartbeat = DateTime.now();
        activation.status = ActivationStatus.active;
        activation.deactivationReason = null;
        await _saveLocalActivation(activation);
        _currentActivation = activation;

        client.close();
        return activation;
      }

      client.close();
    } catch (e) {
      debugPrint('Firestore online sync error (offline or network issue): $e');
    }

    // OFFLINE FALLBACK LOGIC
    // Free Trial allows at most 24 hours offline; Paid Commercial Licenses keep 15-day offline grace.
    final isTrial = !QuotaService().isLicenseActivated;
    final localDaysOffline = activation.daysSinceLastHeartbeat;
    final localHoursOffline = max(0, DateTime.now().difference(activation.lastHeartbeat).inHours);

    if (!activation.isActive) {
      activation.status = ActivationStatus.deactivatedAdmin;
    } else if (isTrial && localHoursOffline >= 24) {
      activation.isActive = false;
      activation.status = ActivationStatus.deactivatedExpired;
      activation.deactivationReason =
          'Free trial offline limit (24 hours) exceeded. Please connect to the internet to verify.';
      await _saveLocalActivation(activation);
    } else if (!isTrial && localDaysOffline >= 15) {
      activation.isActive = false;
      activation.status = ActivationStatus.deactivatedExpired;
      activation.deactivationReason = 'Offline for $localDaysOffline days (15-day limit exceeded)';
      await _saveLocalActivation(activation);
    } else if (!isTrial && localDaysOffline >= 1) {
      // Disconnected for more than 1 day but less than 15 days -> Offline Grace
      activation.status = ActivationStatus.offlineGrace;
    } else {
      activation.status = ActivationStatus.active;
    }

    return activation;
  }

  /// Live pre-slim permission gate checked immediately before starting any single video or batch.
  /// - Blocks immediately if Firestore disables `clientId`, `user_{email}`, or `global_pricing`.
  /// - Requires live online connectivity for unactivated Free Trial runs.
  /// - Preserves 15-day offline grace for paid Commercial Studio Licenses.
  Future<SlimPermissionResult> verifyLiveSlimPermission() async {
    final activation = _currentActivation ?? await loadOrCreateLocalActivation();
    final user = AuthService().currentUser;

    try {
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 4);

      final futures = <Future<_RemoteDocSnapshot>>[
        _fetchDocSnapshot(client, activation.clientId),
        _fetchDocSnapshot(client, 'global_pricing'),
        if (user != null && user.isValid)
          _fetchDocSnapshot(client, 'user_${AuthService.emailToDocId(user.email)}'),
      ];
      final snapshots = await Future.wait(futures);
      client.close();

      final clientSnap = snapshots[0];
      final globalSnap = snapshots[1];
      final userSnap = snapshots.length > 2 ? snapshots[2] : null;
      final anyReachable = clientSnap.reachable || globalSnap.reachable || (userSnap?.reachable ?? false);

      if (anyReachable) {
        _hasVerifiedOnlineThisSession = true;

        final globalBlock = _extractBlockReason(globalSnap.fields, checkGlobalLock: true);
        if (globalBlock != null) {
          final isMaintenanceLock = globalSnap.fields?['maintenance_lock']?['booleanValue'] == true;
          if (isMaintenanceLock) {
            activation.isActive = false;
            activation.status = ActivationStatus.deactivatedAdmin;
            activation.deactivationReason = globalBlock;
            await _saveLocalActivation(activation);
            _currentActivation = activation;
          }
          return SlimPermissionResult(
            allowed: false,
            lockApp: isMaintenanceLock,
            reason: globalBlock,
          );
        }

        final accountBlock = _extractBlockReason(clientSnap.fields) ?? _extractBlockReason(userSnap?.fields);
        if (accountBlock != null) {
          activation.isActive = false;
          activation.status = ActivationStatus.deactivatedAdmin;
          activation.deactivationReason = accountBlock;
          await _saveLocalActivation(activation);
          _currentActivation = activation;
          return SlimPermissionResult(
            allowed: false,
            lockApp: true,
            reason: accountBlock,
          );
        }

        // Sync live quota/trial limit changes so admin quota revocations stop slimming right away
        await QuotaService().refreshLiveStatus(clientId: activation.clientId, user: user);

        activation.isActive = true;
        activation.lastHeartbeat = DateTime.now();
        activation.status = ActivationStatus.active;
        activation.deactivationReason = null;
        await _saveLocalActivation(activation);
        _currentActivation = activation;

        return const SlimPermissionResult(allowed: true);
      }
    } catch (e) {
      debugPrint('Pre-slim online verification error: $e');
    }

    // Offline fallback at slim start:
    // Unactivated Free Trial users require an active internet check before slimming.
    if (!QuotaService().isLicenseActivated) {
      return const SlimPermissionResult(
        allowed: false,
        offlineBlocked: true,
        reason:
            'Internet connection is required to verify your Free Trial before slimming. Paid Commercial Licenses work offline for up to 15 days.',
      );
    }

    // Paid Commercial License keeps 15-day offline grace
    if (!activation.isActive || activation.daysSinceLastHeartbeat >= 15) {
      final wasInactive = !activation.isActive;
      activation.isActive = false;
      activation.status =
          wasInactive ? ActivationStatus.deactivatedAdmin : ActivationStatus.deactivatedExpired;
      await _saveLocalActivation(activation);
      _currentActivation = activation;
      return SlimPermissionResult(
        allowed: false,
        lockApp: true,
        reason: activation.deactivationReason ?? 'Offline limit exceeded. Connect to internet to verify.',
      );
    }

    return const SlimPermissionResult(allowed: true);
  }

  /// Registers a brand new client on Firestore with is_active = true
  Future<void> _registerNewClientOnFirestore(HttpClient client, ClientActivation activation) async {
    final nowIso = DateTime.now().toUtc().toIso8601String();
    final quota = QuotaService();

    final payload = {
      'fields': {
        'app_id': {'stringValue': activation.appId},
        'client_id': {'stringValue': activation.clientId},
        'platform': {'stringValue': activation.platform},
        'is_active': {'booleanValue': true},
        'last_heartbeat': {'stringValue': nowIso},
        'first_registered_at': {'stringValue': nowIso},
        'bytes_slimmed': {'integerValue': quota.totalBytesSlimmed.toString()},
        'tb_slimmed': {'doubleValue': double.parse(quota.totalTbSlimmed.toStringAsFixed(4))},
        'bytes_saved': {'integerValue': quota.totalBytesSaved.toString()},
        'files_count': {'integerValue': quota.totalFilesSlimmed.toString()},
        'quota_limit_bytes': {'integerValue': quota.quotaLimitBytes.toString()},
        'quota_limit_tb': {'doubleValue': double.parse(quota.quotaLimitTb.toStringAsFixed(1))},
      }
    };

    // 1. Write to /apps/{appId}/clients/{clientId}
    final uri1 = Uri.parse(
      'https://firestore.googleapis.com/v1/projects/$projectId/databases/(default)/documents/apps/$appId/clients/${activation.clientId}?key=$apiKey',
    );
    final req1 = await client.patchUrl(uri1);
    req1.headers.contentType = ContentType.json;
    req1.write(jsonEncode(payload));
    final resp1 = await req1.close();
    await resp1.drain();

    // 2. Also mirror to /app_activations/{appId}_{clientId} for fast global query
    final uri2 = Uri.parse(
      'https://firestore.googleapis.com/v1/projects/$projectId/databases/(default)/documents/app_activations/${appId}_${activation.clientId}?key=$apiKey',
    );
    final req2 = await client.patchUrl(uri2);
    req2.headers.contentType = ContentType.json;
    req2.write(jsonEncode(payload));
    final resp2 = await req2.close();
    await resp2.drain();
  }

  /// Updates last_heartbeat timestamp on Firestore
  Future<void> _sendHeartbeatToFirestore(HttpClient client, String clientId, DateTime now) async {
    final nowIso = now.toUtc().toIso8601String();
    final payload = {
      'fields': {
        'last_heartbeat': {'stringValue': nowIso},
      }
    };

    final uri1 = Uri.parse(
      'https://firestore.googleapis.com/v1/projects/$projectId/databases/(default)/documents/apps/$appId/clients/$clientId?updateMask.fieldPaths=last_heartbeat&key=$apiKey',
    );
    final req1 = await client.patchUrl(uri1);
    req1.headers.contentType = ContentType.json;
    req1.write(jsonEncode(payload));
    final resp1 = await req1.close();
    await resp1.drain();

    final uri2 = Uri.parse(
      'https://firestore.googleapis.com/v1/projects/$projectId/databases/(default)/documents/app_activations/${appId}_$clientId?updateMask.fieldPaths=last_heartbeat&key=$apiKey',
    );
    final req2 = await client.patchUrl(uri2);
    req2.headers.contentType = ContentType.json;
    req2.write(jsonEncode(payload));
    final resp2 = await req2.close();
    await resp2.drain();
  }
}
