// ignore_for_file: avoid_web_libraries_in_flutter, deprecated_member_use
import 'dart:html' as html;
import 'dart:typed_data';
import 'temporary_media.dart';

class _Blob implements TemporaryMedia {
  final String _url;
  _Blob(this._url);

  @override
  Uri get uri => Uri.parse(_url);

  @override
  String? get path => null;

  @override
  Future<void> dispose() async => html.Url.revokeObjectUrl(_url);
}

Future<TemporaryMedia> createTemporaryMedia(Uint8List bytes, String extension, String mimeType) async =>
    _Blob(html.Url.createObjectUrlFromBlob(html.Blob([bytes], mimeType)));
