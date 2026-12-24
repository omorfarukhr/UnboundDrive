import 'package:flutter_test/flutter_test.dart';
import 'package:unbounddrive/core/utils/file_utils.dart';

void main() {
  test('sizes are the ones Android shows', () {
    // Telegram shows 38.6 MB for this file and Android 40 MB
    expect(FileUtils.formatBytes(40474624), '40.5 MB');
    expect(FileUtils.formatBytes(428100), '428.1 KB');
    expect(FileUtils.formatBytes(999), '999 B');
    expect(FileUtils.formatBytes(0), '0 B');
  });
}
