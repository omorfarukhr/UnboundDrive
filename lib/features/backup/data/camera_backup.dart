import 'dart:io' as io;
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../../core/platform/device_media.dart';
import '../../../core/telegram/bridge_session.dart';
import '../../../core/transfers/upload_source.dart';
import '../../drive/presentation/controllers/drive_controller.dart';

final cameraBackupProvider = StateNotifierProvider<CameraBackup, BackupStatus>((ref) {
  return CameraBackup(const DeviceMedia(), ref.watch(driveControllerProvider.notifier));
});

@immutable
class BackupStatus {
  final bool enabled;
  final bool photos;
  final bool videos;
  final bool wifiOnly;
  final bool whileCharging;

  /// Files left in the current run, null when nothing is running.
  final int? remaining;

  /// Why nothing happens at the moment.
  final String? waitingFor;
  final DateTime? lastFinished;

  const BackupStatus({
    this.enabled = false,
    this.photos = true,
    this.videos = true,
    this.wifiOnly = true,
    this.whileCharging = false,
    this.remaining,
    this.waitingFor,
    this.lastFinished,
  });

  bool get isRunning => remaining != null;

  BackupStatus settings({bool? enabled, bool? photos, bool? videos, bool? wifiOnly, bool? whileCharging}) =>
      BackupStatus(
        enabled: enabled ?? this.enabled,
        photos: photos ?? this.photos,
        videos: videos ?? this.videos,
        wifiOnly: wifiOnly ?? this.wifiOnly,
        whileCharging: whileCharging ?? this.whileCharging,
        remaining: remaining,
        waitingFor: waitingFor,
        lastFinished: lastFinished,
      );

  BackupStatus progress({int? remaining, String? waitingFor, DateTime? lastFinished}) => BackupStatus(
        enabled: enabled,
        photos: photos,
        videos: videos,
        wifiOnly: wifiOnly,
        whileCharging: whileCharging,
        remaining: remaining,
        waitingFor: waitingFor,
        lastFinished: lastFinished ?? this.lastFinished,
      );
}

/// Uploads new camera pictures while the app is open. Android stops apps in the
/// background, so it continues the next time the app is opened.
class CameraBackup extends StateNotifier<BackupStatus> {
  static const String folderName = "Camera backup";

  final DeviceMedia _media;
  final DriveController _drive;

  CameraBackup(this._media, this._drive) : super(const BackupStatus()) {
    _ready = _loadSettings();
  }

  late final Future<void> _ready;
  bool _running = false;

  Future<void> _loadSettings() async {
    final prefs = await SharedPreferences.getInstance();
    final last = prefs.getInt("ubd_backup_finished");
    if (!mounted) return;
    state = BackupStatus(
      enabled: prefs.getBool("ubd_camera_backup") ?? false,
      photos: prefs.getBool("ubd_pref_backup_photos") ?? true,
      videos: prefs.getBool("ubd_pref_backup_videos") ?? true,
      wifiOnly: prefs.getBool("ubd_pref_wifi_only") ?? true,
      whileCharging: prefs.getBool("ubd_pref_while_charging") ?? false,
      lastFinished: last == null ? null : DateTime.fromMillisecondsSinceEpoch(last),
    );
  }

  Future<void> change({bool? enabled, bool? photos, bool? videos, bool? wifiOnly, bool? whileCharging}) async {
    await _ready;
    state = state.settings(
      enabled: enabled,
      photos: photos,
      videos: videos,
      wifiOnly: wifiOnly,
      whileCharging: whileCharging,
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool("ubd_camera_backup", state.enabled);
    await prefs.setBool("ubd_pref_backup_photos", state.photos);
    await prefs.setBool("ubd_pref_backup_videos", state.videos);
    await prefs.setBool("ubd_pref_wifi_only", state.wifiOnly);
    await prefs.setBool("ubd_pref_while_charging", state.whileCharging);
  }

  /// Asks for access to photos. Returns whether it was given.
  Future<bool> requestAccess() async {
    if ((await _media.conditions()).sdk < 33) return (await Permission.storage.request()).isGranted;
    final answers = await [Permission.photos, Permission.videos].request();
    return answers.values.any((a) => a.isGranted || a.isLimited);
  }

  /// Turns the backup on, for everything or only for pictures taken from now on.
  Future<void> enable({required bool includeExisting, required String phone}) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await _Marker(phone).save(includeExisting ? 0 : now + 1, const []);
    await change(enabled: true);
  }

  /// Uploads what is new. [now] skips the Wi-Fi and charging conditions.
  Future<void> run({required String phone, bool now = false}) async {
    await _ready;
    if (_running || !mounted || !state.enabled) return;
    _running = true;
    try {
      final passphrase = await _drive.getSavedPassphrase(phone);
      if (passphrase == null || passphrase.isEmpty) return _wait("your vault passphrase");
      final problem = now ? null : await _unmetCondition();
      if (problem != null) return _wait(problem);
      await _uploadNew(phone, passphrase, ignoreConditions: now);
    } on BridgeLoginRequired {
      _wait("you to log in again");
    } catch (_) {
      _wait("a working connection");
    } finally {
      _running = false;
    }
  }

  void _wait(String reason) {
    if (mounted) state = state.progress(waitingFor: reason);
  }

  Future<String?> _unmetCondition() async {
    final conditions = await _media.conditions();
    if (!conditions.online) return "a working connection";
    if (state.wifiOnly && !conditions.unmetered) return "Wi-Fi";
    if (state.whileCharging && !conditions.charging) return "the charger";
    return null;
  }

  Future<void> _uploadNew(String phone, String passphrase, {required bool ignoreConditions}) async {
    final marker = _Marker(phone);
    var (since, done) = await marker.load();
    final cache = await io.Directory("${(await getTemporaryDirectory()).path}/backup").create(recursive: true);

    while (true) {
      // Several pictures can have the same second, so that second is asked for again
      final found = (await _media.newMedia(since: since - 1, images: state.photos, videos: state.videos))
          .where((m) => !done.contains(m.uri))
          .toList();
      if (found.isEmpty) break;

      for (int i = 0; i < found.length; i++) {
        if (!mounted || !state.enabled) return;
        final problem = ignoreConditions ? null : await _unmetCondition();
        if (problem != null) return _wait(problem);
        state = state.progress(remaining: found.length - i);

        final item = found[i];
        final copy = io.File("${cache.path}/${Uri.encodeComponent(item.uri)}");
        try {
          bool readable = true;
          try {
            await _media.copyMedia(item.uri, copy.path);
          } catch (_) {
            readable = false; // deleted since, nothing to save
          }
          if (readable && await copy.length() > 0) {
            await _drive.backUp(
              await FileSource.open(copy.path, name: item.name),
              folderName: folderName,
              passphrase: passphrase,
              userPhone: phone,
            );
          }
        } finally {
          if (await copy.exists()) await copy.delete();
        }
        done = item.added > since ? [item.uri] : [...done, item.uri];
        since = item.added > since ? item.added : since;
        await marker.save(since, done);
      }
    }
    if (!mounted) return;
    state = state.progress(lastFinished: DateTime.now());
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt("ubd_backup_finished", state.lastFinished!.millisecondsSinceEpoch);
  }
}

/// How far the backup of one account got.
class _Marker {
  final String _key;
  _Marker(String phone) : _key = "ubd_backup_${phone.replaceAll(RegExp(r'\D'), '')}";

  Future<(int, List<String>)> load() async {
    final prefs = await SharedPreferences.getInstance();
    return (prefs.getInt("${_key}_since") ?? 0, prefs.getStringList("${_key}_done") ?? const <String>[]);
  }

  Future<void> save(int since, List<String> done) async {
    final prefs = await SharedPreferences.getInstance();
    // The list first: after a crash in between, a picture is uploaded twice at worst
    await prefs.setStringList("${_key}_done", done);
    await prefs.setInt("${_key}_since", since);
  }
}
