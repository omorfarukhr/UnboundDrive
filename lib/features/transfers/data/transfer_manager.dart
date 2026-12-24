import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../domain/models/transfer_item.dart';

final transferManagerProvider = StateNotifierProvider<TransferManager, List<TransferItem>>((ref) {
  return TransferManager();
});

class TransferManager extends StateNotifier<List<TransferItem>> {
  TransferManager() : super([]);

  void addTransfer(TransferItem item) {
    state = [item, ...state];
  }

  /// Adds an unfinished upload unless it is already listed.
  void addResumable(TransferItem item) {
    if (state.any((i) => i.resumeKey == item.resumeKey)) return;
    state = [...state, item];
  }

  /// Removes the waiting entry of an upload, because it continues or was given up.
  void removeResumable(String key) {
    state = state.where((i) => !(i.canResume && i.resumeKey == key)).toList();
  }

  /// From now on the upload can continue after an interruption.
  void setResumeKey(String id, String key) {
    state = [for (final i in state) i.id == id ? i.copyWith(resumeKey: key) : i];
  }

  void updateProgress({
    required String id,
    required int bytesTransferred,
    required double progress,
    required String speed,
    String? stage,
  }) {
    state = state.map((item) {
      if (item.id == id) {
        return item.copyWith(
          bytesTransferred: bytesTransferred,
          progress: progress,
          speed: speed,
          stage: stage,
          status: progress >= 1.0 ? TransferStatus.completed : TransferStatus.inProgress,
        );
      }
      return item;
    }).toList();
  }

  void completeTransfer(String id) {
    state = state.map((item) {
      if (item.id == id) {
        return item.copyWith(
          progress: 1.0,
          status: TransferStatus.completed,
          bytesTransferred: item.totalBytes,
          speed: "",
          stage: "",
        );
      }
      return item;
    }).toList();
  }

  /// An error without the name of its class.
  static String explain(Object error) => "$error".replaceFirst(RegExp(r'^(\w*Exception|Bad state): '), '');

  void failTransfer(String id, Object error) {
    state = state.map((item) {
      if (item.id == id) {
        return item.copyWith(
          status: TransferStatus.failed,
          errorMessage: explain(error),
          speed: "",
          stage: "",
        );
      }
      return item;
    }).toList();
  }

  void clear() => state = const [];

  void clearCompleted() {
    state = state.where((item) => item.status != TransferStatus.completed).toList();
  }
}
