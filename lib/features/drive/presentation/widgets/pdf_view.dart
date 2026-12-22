import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import '../../../../app/theme/app_colors.dart';
import '../../../../core/platform/device_media.dart';
import '../../../../core/platform/temporary_media.dart';
import 'pdf_frame_stub.dart' if (dart.library.html) 'pdf_frame_web.dart';

/// Shows a PDF with what the system offers: Android draws the pages, browsers
/// have their own viewer.
class PdfView extends StatefulWidget {
  final Uint8List bytes;
  final double height;

  const PdfView({super.key, required this.bytes, this.height = 420});

  @override
  State<PdfView> createState() => _PdfViewState();
}

class _PdfViewState extends State<PdfView> {
  final _pages = <int, Future<Uint8List>>{};
  TemporaryMedia? _file;
  int _count = 0;
  String? _error;

  @override
  void initState() {
    super.initState();
    _open();
  }

  Future<void> _open() async {
    try {
      if (!kIsWeb && !DeviceMedia.isSupported) throw UnsupportedError("no viewer");
      final file = await TemporaryMedia.create(widget.bytes, extension: 'pdf', mimeType: 'application/pdf');
      if (!mounted) return await file.dispose();
      _file = file;
      final count = kIsWeb ? 1 : await const DeviceMedia().pdfPageCount(file.path!);
      if (mounted) setState(() => _count = count);
    } catch (_) {
      if (mounted) setState(() => _error = "This PDF cannot be shown here. Download it to open it in another app.");
    }
  }

  @override
  void dispose() {
    _file?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final file = _file;
    Widget content;
    if (_error != null) {
      content = Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(_error!, textAlign: TextAlign.center, style: const TextStyle(color: AppColors.textMuted)),
        ),
      );
    } else if (file == null || _count == 0) {
      content = const Center(child: CircularProgressIndicator(strokeWidth: 3));
    } else if (kIsWeb) {
      content = buildPdfFrame(file.uri);
    } else {
      final width = (MediaQuery.sizeOf(context).width * MediaQuery.devicePixelRatioOf(context)).round();
      content = InteractiveViewer(
        maxScale: 4,
        child: ListView.separated(
          itemCount: _count,
          separatorBuilder: (_, __) => const SizedBox(height: 8),
          itemBuilder: (_, page) => FutureBuilder(
            future: _pages[page] ??= const DeviceMedia().pdfPage(file.path!, page, width: width.clamp(320, 1600)),
            builder: (_, snapshot) => snapshot.hasData
                ? Image.memory(snapshot.data!, fit: BoxFit.fitWidth, gaplessPlayback: true)
                : SizedBox(
                    height: widget.height,
                    child: Center(
                      child: snapshot.hasError
                          ? Text("Page ${page + 1} cannot be shown", style: const TextStyle(color: AppColors.textMuted))
                          : const CircularProgressIndicator(strokeWidth: 3),
                    ),
                  ),
          ),
        ),
      );
    }
    return Container(height: widget.height, color: const Color(0xFF151922), child: content);
  }
}
