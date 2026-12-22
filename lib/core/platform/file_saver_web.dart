// ignore_for_file: avoid_web_libraries_in_flutter, deprecated_member_use
import 'dart:async';
import 'dart:html' as html;
import 'dart:typed_data';
import 'file_saver.dart' show SavedFile;

Future<SavedFile> saveFile(String name, Stream<Uint8List> parts) async {
  final url = html.Url.createObjectUrlFromBlob(html.Blob(await parts.toList()));
  final link = html.AnchorElement(href: url)
    ..setAttribute("download", name)
    ..style.display = "none";
  html.document.body?.children.add(link);
  link.click();
  link.remove();
  // The browser still reads from it after the click
  Timer(const Duration(minutes: 2), () => html.Url.revokeObjectUrl(url));
  return const SavedFile(place: "your browser's downloads");
}
