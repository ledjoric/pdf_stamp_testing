import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:signature/signature.dart';

import 'pdf_source.dart';
import 'pdf_stamper.dart';

class TestPage extends StatefulWidget {
  const TestPage({super.key, required this.source});

  final PdfSource source;

  @override
  State<TestPage> createState() => TestPageState();
}

class TestPageState extends State<TestPage> {
  final _pdfViewerController = PdfViewerController();

  final List<_Stamp> _stamps = [];
  int? _focusedIndex;
  bool _isStamping = false;
  int _nextStampId = 0;

  Future<void> _openSignatureSheet() async {
    final imageData = await showModalBottomSheet<Uint8List>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (context) => const _SignatureBottomSheet(),
    );

    if (imageData == null || !mounted) return;

    final codec = await ui.instantiateImageCodec(imageData);
    final frame = await codec.getNextFrame();
    final imgW = frame.image.width.toDouble();
    final imgH = frame.image.height.toDouble();
    frame.image.dispose();
    if (!mounted) return;

    const double baseWidth = 200.0;
    final aspect = imgW / imgH;
    final initSize = Size(baseWidth, baseWidth / aspect);

    final screen = MediaQuery.of(context).size;
    setState(() {
      _stamps.add(
        _Stamp(
          id: 'stamp-${_nextStampId++}',
          bytes: imageData,
          position: Offset(
            screen.width / 2 - initSize.width / 2,
            screen.height / 2 - initSize.height / 2,
          ),
          size: initSize,
        ),
      );
      _focusedIndex = _stamps.length - 1;
    });
  }

  void _onOverlayMove(int index, Offset delta) {
    setState(() {
      final s = _stamps[index];
      s.position += delta;
    });
  }

  void _onOverlayResize(int index, Alignment corner, Offset delta) {
    setState(() {
      final s = _stamps[index];
      final aspect = s.size.width / s.size.height;

      double left = s.position.dx;
      double top = s.position.dy;
      double right = left + s.size.width;
      double bottom = top + s.size.height;

      final dw = delta.dx * corner.x;
      final dh = dw / aspect;

      if (corner.x > 0) {
        right = left + s.size.width + dw;
      } else {
        left = right - s.size.width - dw;
      }

      if (corner.y > 0) {
        bottom = top + s.size.height + dh;
      } else {
        top = bottom - s.size.height - dh;
      }

      const double minSize = 40.0;
      if (right - left < minSize || bottom - top < minSize) return;

      s.position = Offset(left, top);
      s.size = Size(right - left, bottom - top);
    });
  }

  void _focusStamp(int index) {
    setState(() => _focusedIndex = index);
  }

  void _duplicateStamp(int index) {
    setState(() {
      final s = _stamps[index];
      _stamps.add(
        _Stamp(
          id: 'stamp-${_nextStampId++}',
          bytes: s.bytes,
          position: s.position + const Offset(16, 16),
          size: s.size,
        ),
      );
      _focusedIndex = _stamps.length - 1;
    });
  }

  void _deleteStamp(int index) {
    setState(() {
      _stamps.removeAt(index);
      _focusedIndex = null;
    });
  }

  _StampTarget? _computePdfRectFor(_Stamp stamp) {
    if (!_pdfViewerController.isReady) return null;

    final center =
        stamp.position + Offset(stamp.size.width / 2, stamp.size.height / 2);

    final hit = _pdfViewerController.getPdfPageHitTestResult(
      center,
      useDocumentLayoutCoordinates: false,
    );
    if (hit == null) return null;

    final page = hit.page;
    final pageNumber = page.pageNumber;
    final pageRect = _pdfViewerController.layout.pageLayouts[pageNumber - 1];

    final invMatrix = Matrix4.inverted(_pdfViewerController.value);
    final docTL = invMatrix.transformOffset(stamp.position);
    final docBR = invMatrix.transformOffset(
      stamp.position + Offset(stamp.size.width, stamp.size.height),
    );

    final pageLocalTL = docTL - pageRect.topLeft;
    final pageLocalBR = docBR - pageRect.topLeft;

    final scaledRect = Rect.fromLTRB(
      pageLocalTL.dx,
      pageLocalTL.dy,
      pageLocalBR.dx,
      pageLocalBR.dy,
    );
    final pdfRect = scaledRect.toPdfRect(page: page, scaledPageSize: pageRect.size);

    return _StampTarget(
      pageNumber: pageNumber,
      x: pdfRect.left,
      y: pdfRect.bottom,
      width: pdfRect.right - pdfRect.left,
      height: pdfRect.top - pdfRect.bottom,
    );
  }

  Future<void> _onDone() async {
    if (_stamps.isEmpty) return;

    final placements = <StampPlacement>[];
    int skipped = 0;
    for (final stamp in _stamps) {
      final t = _computePdfRectFor(stamp);
      if (t == null) {
        skipped++;
        continue;
      }
      placements.add(
        StampPlacement(
          signaturePng: stamp.bytes,
          pageNumber: t.pageNumber,
          x: t.x,
          y: t.y,
          width: t.width,
          height: t.height,
        ),
      );
    }

    if (placements.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Please position at least one signature over the PDF.'),
        ),
      );
      return;
    }

    if (skipped > 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('$skipped signature(s) were not over a page and were skipped.')),
      );
    }

    setState(() => _isStamping = true);

    try {
      final stampedBytes = await stampSignaturesIntoPdf(
        source: widget.source,
        placements: placements,
      );

      if (!mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => _PdfPreviewPage(pdfBytes: stampedBytes),
        ),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to stamp PDF: $e')),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _isStamping = false;
          _stamps.clear();
          _focusedIndex = null;
        });
      }
    }
  }

  Widget _buildPdfViewer() {
    final source = widget.source;
    return switch (source) {
      PdfAssetSource() => PdfViewer.asset(
        source.path,
        controller: _pdfViewerController,
      ),
      PdfUriSource() => PdfViewer.uri(
        source.uri,
        controller: _pdfViewerController,
      ),
    };
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.source.displayName)),
      body: Stack(
        children: [
          _buildPdfViewer(),
          for (int i = 0; i < _stamps.length; i++)
            _SignatureOverlay(
              key: ValueKey(_stamps[i].id),
              stamp: _stamps[i],
              isFocused: i == _focusedIndex,
              onTap: () => _focusStamp(i),
              onMove: (delta) => _onOverlayMove(i, delta),
              onResize: (corner, delta) => _onOverlayResize(i, corner, delta),
              onDuplicate: () => _duplicateStamp(i),
              onDelete: () => _deleteStamp(i),
            ),
          if (_isStamping)
            const ColoredBox(
              color: Color(0x88000000),
              child: Center(child: CircularProgressIndicator()),
            ),
        ],
      ),
      floatingActionButton:
          _isStamping
              ? null
              : FloatingActionButton.extended(
                onPressed: _openSignatureSheet,
                icon: const Icon(Icons.draw),
                label: const Text('Add Signature'),
              ),
      bottomNavigationBar:
          _stamps.isNotEmpty
              ? SafeArea(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  child: FilledButton(
                    onPressed: _isStamping ? null : _onDone,
                    child: const Text('Done'),
                  ),
                ),
              )
              : null,
    );
  }
}

class _Stamp {
  _Stamp({
    required this.id,
    required this.bytes,
    required this.position,
    required this.size,
  });

  final String id;
  final Uint8List bytes;
  Offset position;
  Size size;
}

class _StampTarget {
  const _StampTarget({
    required this.pageNumber,
    required this.x,
    required this.y,
    required this.width,
    required this.height,
  });

  final int pageNumber;
  final double x;
  final double y;
  final double width;
  final double height;
}

// ---------------------------------------------------------------------------

class _SignatureOverlay extends StatelessWidget {
  const _SignatureOverlay({
    super.key,
    required this.stamp,
    required this.isFocused,
    required this.onTap,
    required this.onMove,
    required this.onResize,
    required this.onDuplicate,
    required this.onDelete,
  });

  final _Stamp stamp;
  final bool isFocused;
  final VoidCallback onTap;
  final void Function(Offset delta) onMove;
  final void Function(Alignment corner, Offset delta) onResize;
  final VoidCallback onDuplicate;
  final VoidCallback onDelete;

  static const double _handleSize = 24.0;
  static const double _handleRadius = _handleSize / 2;
  static const double _actionBarHeight = 44.0;
  static const double _actionBarGap = 8.0;

  @override
  Widget build(BuildContext context) {
    // Outer box is padded to include the handles (and action bar when focused)
    // so they stay inside the hit-test area. The image is then anchored inside
    // so its on-screen rect matches stamp.position/size exactly.
    final topExtra =
        isFocused ? (_handleRadius + _actionBarHeight + _actionBarGap) : _handleRadius;
    const double sideExtra = _handleRadius;
    final bottomExtra = _handleRadius;
    return Positioned(
      left: stamp.position.dx - sideExtra,
      top: stamp.position.dy - topExtra,
      width: stamp.size.width + sideExtra * 2,
      height: stamp.size.height + topExtra + bottomExtra,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned(
            left: sideExtra,
            top: topExtra,
            width: stamp.size.width,
            height: stamp.size.height,
            child: GestureDetector(
              onTap: onTap,
              onPanUpdate: (d) {
                if (isFocused) onMove(d.delta);
              },
              child: Container(
                decoration: BoxDecoration(
                  border: Border.all(
                    color:
                        isFocused
                            ? Theme.of(context).colorScheme.primary
                            : Colors.grey.shade500,
                    width: isFocused ? 2 : 1,
                  ),
                ),
                child: Image.memory(stamp.bytes, fit: BoxFit.fill),
              ),
            ),
          ),
          if (isFocused) ...[
            Positioned(
              left: sideExtra,
              top: 0,
              height: _actionBarHeight,
              child: Material(
                elevation: 4,
                borderRadius: BorderRadius.circular(8),
                color: Theme.of(context).colorScheme.surface,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: 'Duplicate',
                      icon: const Icon(Icons.copy),
                      onPressed: onDuplicate,
                    ),
                    IconButton(
                      tooltip: 'Delete',
                      icon: const Icon(Icons.delete_outline),
                      onPressed: onDelete,
                    ),
                  ],
                ),
              ),
            ),
            _buildHandle(Alignment.topLeft, left: 0, top: topExtra - _handleRadius),
            _buildHandle(Alignment.topRight, right: 0, top: topExtra - _handleRadius),
            _buildHandle(Alignment.bottomLeft, left: 0, bottom: 0),
            _buildHandle(Alignment.bottomRight, right: 0, bottom: 0),
          ],
        ],
      ),
    );
  }

  Widget _buildHandle(
    Alignment alignment, {
    double? left,
    double? top,
    double? right,
    double? bottom,
  }) {
    return Positioned(
      left: left,
      top: top,
      right: right,
      bottom: bottom,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanUpdate: (d) => onResize(alignment, d.delta),
        child: Container(
          width: _handleSize,
          height: _handleSize,
          decoration: const BoxDecoration(
            color: Color(0xFF6750A4),
            shape: BoxShape.circle,
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------

class _SignatureBottomSheet extends StatefulWidget {
  const _SignatureBottomSheet();

  @override
  State<_SignatureBottomSheet> createState() => _SignatureBottomSheetState();
}

class _SignatureBottomSheetState extends State<_SignatureBottomSheet> {
  late final SignatureController _controller;

  @override
  void initState() {
    super.initState();
    _controller = SignatureController(
      penStrokeWidth: 2,
      penColor: Colors.black,
      exportBackgroundColor: Colors.transparent,
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _confirm() async {
    if (_controller.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please draw your signature first.')),
      );
      return;
    }

    final imageData = await _controller.toPngBytes();
    if (!mounted) return;

    Navigator.of(context).pop(imageData);
  }

  void _clear() {
    _controller.clear();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            'Draw your signature',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 12),
          Container(
            height: 220,
            decoration: BoxDecoration(
              border: Border.all(color: Colors.grey.shade400),
              borderRadius: BorderRadius.circular(8),
              color: Colors.white,
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: Signature(controller: _controller, backgroundColor: Colors.white),
            ),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(onPressed: _clear, child: const Text('Clear')),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton(onPressed: _confirm, child: const Text('Confirm')),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------

class _PdfPreviewPage extends StatelessWidget {
  const _PdfPreviewPage({required this.pdfBytes});

  final Uint8List pdfBytes;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Preview'),
        leading: IconButton(
          icon: const Icon(Icons.close),
          onPressed: () => Navigator.of(context).pop(),
        ),
      ),
      body: PdfViewer.data(pdfBytes, sourceName: 'preview'),
    );
  }
}
