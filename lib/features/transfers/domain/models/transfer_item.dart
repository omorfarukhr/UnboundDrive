enum TransferType { upload, download }

enum TransferStatus { queued, inProgress, paused, completed, failed }

class TransferItem {
  final String id;
  final String fileName;
  final int totalBytes;
  final int bytesTransferred;
  final TransferType type;
  final TransferStatus status;
  final double progress;
  final String speed;

  /// What is happening right now, for example "Encrypting".
  final String stage;
  final bool isEncrypted;
  final String? errorMessage;
  final DateTime createdAt;

  /// Set for uploads that can continue where they stopped.
  final String? resumeKey;

  const TransferItem({
    required this.id,
    required this.fileName,
    required this.totalBytes,
    this.bytesTransferred = 0,
    required this.type,
    this.status = TransferStatus.queued,
    this.progress = 0.0,
    this.speed = "",
    this.stage = "",
    this.isEncrypted = true,
    this.errorMessage,
    required this.createdAt,
    this.resumeKey,
  });

  bool get canResume =>
      resumeKey != null && (status == TransferStatus.failed || status == TransferStatus.paused);

  TransferItem copyWith({
    String? id,
    String? fileName,
    int? totalBytes,
    int? bytesTransferred,
    TransferType? type,
    TransferStatus? status,
    double? progress,
    String? speed,
    String? stage,
    bool? isEncrypted,
    String? errorMessage,
    DateTime? createdAt,
    String? resumeKey,
  }) {
    return TransferItem(
      id: id ?? this.id,
      fileName: fileName ?? this.fileName,
      totalBytes: totalBytes ?? this.totalBytes,
      bytesTransferred: bytesTransferred ?? this.bytesTransferred,
      type: type ?? this.type,
      status: status ?? this.status,
      progress: progress ?? this.progress,
      speed: speed ?? this.speed,
      stage: stage ?? this.stage,
      isEncrypted: isEncrypted ?? this.isEncrypted,
      errorMessage: errorMessage ?? this.errorMessage,
      createdAt: createdAt ?? this.createdAt,
      resumeKey: resumeKey ?? this.resumeKey,
    );
  }
}
