import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// A picture or video the camera saved.
class CameraMedia {
  final String uri;
  final String name;
  final int size;

  /// Seconds since 1970, as Android stores it.
  final int added;

  const CameraMedia({required this.uri, required this.name, required this.size, required this.added});
}

class DeviceConditions {
  final bool online;
  final bool unmetered;
  final bool charging;
  final int sdk;

  const DeviceConditions({required this.online, required this.unmetered, required this.charging, required this.sdk});
}

/// Android's Downloads folder, camera pictures and PDF pages. See MediaChannel.kt.
class DeviceMedia {
  static const MethodChannel _channel = MethodChannel('app.unbounddrive/media');

  const DeviceMedia();

  static bool get isSupported => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  Future<String> saveToDownloads(String path, String name) async =>
      (await _channel.invokeMethod<String>('saveToDownloads', {'path': path, 'name': name}))!;

  /// Returns false if no app can open the file.
  Future<bool> open(String uri, String name) async =>
      (await _channel.invokeMethod<bool>('open', {'uri': uri, 'name': name}))!;

  Future<List<CameraMedia>> newMedia({
    required int since,
    required bool images,
    required bool videos,
    int limit = 500,
  }) async {
    final found = await _channel.invokeListMethod<Map<dynamic, dynamic>>('newMedia', {
      'since': since,
      'images': images,
      'videos': videos,
      'limit': limit,
    });
    return [
      for (final m in found!)
        CameraMedia(
          uri: m['uri'] as String,
          name: m['name'] as String,
          size: m['size'] as int,
          added: m['added'] as int,
        ),
    ];
  }

  Future<void> copyMedia(String uri, String path) =>
      _channel.invokeMethod<void>('copyMedia', {'uri': uri, 'path': path});

  Future<DeviceConditions> conditions() async {
    final c = (await _channel.invokeMapMethod<String, dynamic>('conditions'))!;
    return DeviceConditions(
      online: c['online'] as bool,
      unmetered: c['unmetered'] as bool,
      charging: c['charging'] as bool,
      sdk: c['sdk'] as int,
    );
  }

  Future<int> pdfPageCount(String path) async =>
      (await _channel.invokeMethod<int>('pdfPageCount', {'path': path}))!;

  Future<Uint8List> pdfPage(String path, int page, {required int width}) async =>
      (await _channel.invokeMethod<Uint8List>('pdfPage', {'path': path, 'page': page, 'width': width}))!;
}
