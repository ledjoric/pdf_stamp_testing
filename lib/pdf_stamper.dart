import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/services.dart' show rootBundle;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:pdfrx/pdfrx.dart' as pdfrx;

import 'pdf_source.dart';

/// A single signature placement in PDF coordinates (origin bottom-left, points).
class StampPlacement {
  const StampPlacement({
    required this.signaturePng,
    required this.pageNumber,
    required this.x,
    required this.y,
    required this.width,
    required this.height,
  });

  final Uint8List signaturePng;
  final int pageNumber;
  final double x;
  final double y;
  final double width;
  final double height;
}

/// Stamps every placement in [placements] into the PDF described by [source].
///
/// Returns the bytes of the new stamped PDF.
Future<Uint8List> stampSignaturesIntoPdf({
  required PdfSource source,
  required List<StampPlacement> placements,
}) async {
  final pdfBytes = await _loadPdfBytes(source);
  final srcDoc = await pdfrx.PdfDocument.openData(pdfBytes);

  final outDoc = pw.Document();

  // Cache MemoryImages per unique signature bytes to avoid re-decoding.
  final sigImageCache = <Uint8List, pw.MemoryImage>{};
  pw.MemoryImage sigImageFor(Uint8List bytes) =>
      sigImageCache.putIfAbsent(bytes, () => pw.MemoryImage(bytes));

  for (int i = 1; i <= srcDoc.pages.length; i++) {
    final page = srcDoc.pages[i - 1];

    const double dpiScale = 2.0;
    final pdfImage = await page.render(
      fullWidth: page.width * dpiScale,
      fullHeight: page.height * dpiScale,
    );

    if (pdfImage == null) continue;

    final uiImage = await pdfImage.createImage();
    final byteData = await uiImage.toByteData(format: ui.ImageByteFormat.png);
    uiImage.dispose();
    pdfImage.dispose();

    if (byteData == null) continue;

    final pagePngBytes = byteData.buffer.asUint8List();
    final bgImage = pw.MemoryImage(pagePngBytes);
    final pageFormat = PdfPageFormat(page.width, page.height);

    final pagePlacements =
        placements.where((p) => p.pageNumber == i).toList();

    if (pagePlacements.isEmpty) {
      outDoc.addPage(
        pw.Page(
          pageFormat: pageFormat,
          margin: pw.EdgeInsets.zero,
          build: (_) => pw.Image(bgImage, fit: pw.BoxFit.fill),
        ),
      );
      continue;
    }

    outDoc.addPage(
      pw.Page(
        pageFormat: pageFormat,
        margin: pw.EdgeInsets.zero,
        build:
            (_) => pw.Stack(
              children: [
                pw.Positioned.fill(child: pw.Image(bgImage, fit: pw.BoxFit.fill)),
                for (final p in pagePlacements)
                  pw.Positioned(
                    left: p.x,
                    bottom: p.y,
                    child: pw.SizedBox(
                      width: p.width,
                      height: p.height,
                      child: pw.Image(sigImageFor(p.signaturePng), fit: pw.BoxFit.fill),
                    ),
                  ),
              ],
            ),
      ),
    );
  }

  srcDoc.dispose();
  return outDoc.save();
}

Future<Uint8List> _loadPdfBytes(PdfSource source) => switch (source) {
  PdfAssetSource() => _loadAsset(source.path),
  PdfUriSource() => _downloadUri(source.uri),
};

Future<Uint8List> _loadAsset(String path) async {
  final data = await rootBundle.load(path);
  return data.buffer.asUint8List();
}

Future<Uint8List> _downloadUri(Uri uri) async {
  final doc = await pdfrx.PdfDocument.openUri(uri);
  final bytes = await doc.encodePdf();
  doc.dispose();
  return bytes;
}
