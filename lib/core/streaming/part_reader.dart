import 'dart:typed_data';

/// One stored part of a file, readable while the rest is still arriving.
abstract class PartReader {
  /// Its size in Telegram, encryption included.
  int get length;

  /// Waits until the bytes from [start] to [end] are there. As long as
  /// [isCurrent], the download jumps to where they are.
  Future<Uint8List> read(int start, int end, {bool Function()? isCurrent});

  /// The path of the part once all of it has arrived.
  Future<String> get whole;

  /// Ends the download and removes what has arrived.
  Future<void> close();
}
