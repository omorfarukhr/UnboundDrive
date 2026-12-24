import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../app/theme/app_colors.dart';
import '../../../../core/utils/file_utils.dart';
import '../../../auth/presentation/controllers/auth_controller.dart';
import '../../../drive/presentation/controllers/drive_controller.dart';
import '../../../drive/presentation/widgets/require_passphrase.dart';
import '../../data/transfer_manager.dart';
import '../../domain/models/transfer_item.dart';

class TransferCenterScreen extends ConsumerWidget {
  const TransferCenterScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final transfers = ref.watch(transferManagerProvider);
    final uploads = transfers.where((t) => t.type == TransferType.upload).toList();
    final downloads = transfers.where((t) => t.type == TransferType.download).toList();
    String title(String name, List<TransferItem> items) => items.isEmpty ? name : "$name (${items.length})";

    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: const Text(
            "Transfer Center",
            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 20),
          ),
          actions: [
            if (transfers.any((t) => t.status == TransferStatus.completed))
              TextButton(
                onPressed: () => ref.read(transferManagerProvider.notifier).clearCompleted(),
                child: const Text("Clear Done", style: TextStyle(color: AppColors.accent)),
              ),
          ],
          bottom: TabBar(
            labelColor: AppColors.accent,
            unselectedLabelColor: AppColors.textMuted,
            indicatorColor: AppColors.accent,
            dividerColor: AppColors.darkBorder,
            tabs: [
              Tab(text: title("Uploads", uploads)),
              Tab(text: title("Downloads", downloads)),
            ],
          ),
        ),
        body: TabBarView(
          children: [
            _buildList(context, ref, uploads, Icons.upload_rounded, "No uploads",
                "Files you upload appear here, with their progress and speed."),
            _buildList(context, ref, downloads, Icons.download_rounded, "No downloads",
                "Files you save on this device appear here."),
          ],
        ),
      ),
    );
  }

  Widget _buildList(
    BuildContext context,
    WidgetRef ref,
    List<TransferItem> items,
    IconData icon,
    String emptyTitle,
    String emptyText,
  ) {
    if (items.isNotEmpty) {
      return ListView.separated(
        padding: const EdgeInsets.all(16),
        itemCount: items.length,
        separatorBuilder: (_, __) => const SizedBox(height: 12),
        itemBuilder: (context, index) => _buildTransferCard(context, ref, items[index]),
      );
    }
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(color: AppColors.darkCard, borderRadius: BorderRadius.circular(24)),
            child: Icon(icon, size: 56, color: AppColors.primaryLight),
          ),
          const SizedBox(height: 20),
          Text(
            emptyTitle,
            style: const TextStyle(color: AppColors.textLight, fontWeight: FontWeight.bold, fontSize: 18),
          ),
          const SizedBox(height: 8),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            child: Text(
              emptyText,
              textAlign: TextAlign.center,
              style: const TextStyle(color: AppColors.textMuted, fontSize: 13),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _withPassphrase(
    BuildContext context,
    WidgetRef ref,
    Future<void> Function(DriveController drive, String passphrase, String? phone) action,
  ) async {
    final drive = ref.read(driveControllerProvider.notifier);
    final phone = ref.read(authControllerProvider).phoneNumber;
    final messenger = ScaffoldMessenger.of(context);
    try {
      final passphrase = await requirePassphrase(context, ref);
      if (passphrase == null) return;
      await action(drive, passphrase, phone);
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(TransferManager.explain(e)), backgroundColor: AppColors.error));
    }
  }

  Widget _buildResumeActions(BuildContext context, WidgetRef ref, String key) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        TextButton(
          onPressed: () => _withPassphrase(
            context,
            ref,
            (drive, pass, phone) => drive.discardUpload(key, masterPassword: pass, userPhone: phone),
          ),
          child: const Text("Discard", style: TextStyle(color: AppColors.textMuted)),
        ),
        const SizedBox(width: 4),
        TextButton.icon(
          onPressed: () => _withPassphrase(
            context,
            ref,
            (drive, pass, phone) => drive.resumeUpload(key, masterPassword: pass, userPhone: phone),
          ),
          icon: const Icon(Icons.play_arrow_rounded, size: 18),
          label: const Text("Resume"),
        ),
      ],
    );
  }

  Widget _buildTransferCard(BuildContext context, WidgetRef ref, TransferItem item) {
    final isUpload = item.type == TransferType.upload;
    final isDone = item.status == TransferStatus.completed;
    final isFailed = item.status == TransferStatus.failed;

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.darkCard,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.darkBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: isUpload
                      ? AppColors.primary.withValues(alpha: 0.15)
                      : AppColors.accent.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(
                  isUpload ? Icons.upload_rounded : Icons.download_rounded,
                  color: isUpload ? AppColors.primaryLight : AppColors.accent,
                  size: 22,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.fileName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: AppColors.textLight,
                        fontWeight: FontWeight.w600,
                        fontSize: 15,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          "${FileUtils.formatBytes(item.bytesTransferred)} / ${FileUtils.formatBytes(item.totalBytes)}",
                          style: const TextStyle(color: AppColors.textMuted, fontSize: 11),
                        ),
                        if (item.isEncrypted) ...[
                          const SizedBox(width: 6),
                          const Icon(Icons.lock_rounded, size: 12, color: AppColors.accent),
                          const Text(" Encrypted", style: TextStyle(color: AppColors.accent, fontSize: 10)),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
              if (isDone)
                const Icon(Icons.check_circle_rounded, color: AppColors.success, size: 24)
              else if (isFailed)
                const Icon(Icons.error_outline_rounded, color: AppColors.error, size: 24)
              else if (item.status == TransferStatus.paused)
                const Icon(Icons.pause_circle_outline_rounded, color: AppColors.textMuted, size: 24)
              else
                Text(
                  item.speed,
                  style: const TextStyle(
                    color: AppColors.accent,
                    fontWeight: FontWeight.bold,
                    fontSize: 13,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 12),
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: LinearProgressIndicator(
              // Moving while Telegram has not confirmed anything yet
              value: item.status == TransferStatus.inProgress && item.progress == 0 ? null : item.progress,
              minHeight: 6,
              backgroundColor: const Color(0xFF334155),
              valueColor: AlwaysStoppedAnimation<Color>(
                isDone
                    ? AppColors.success
                    : isFailed
                        ? AppColors.error
                        : AppColors.accent,
              ),
            ),
          ),
          if (isFailed ? item.errorMessage != null : item.stage.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              isFailed ? item.errorMessage! : item.stage,
              style: TextStyle(color: isFailed ? AppColors.error : AppColors.textMuted, fontSize: 12),
            ),
          ],
          if (item.canResume) _buildResumeActions(context, ref, item.resumeKey!),
        ],
      ),
    );
  }
}
