# PDF Signature Stamping — Full Implementation Guide

This document describes the complete PDF signature stamping feature built in this test project, in enough detail to re-implement it in another Flutter app. It covers the approach, packages, file layout, data model, UI, coordinate math, and all the edge cases that were hit along the way.

---

## 1. What the feature does

1. User opens a PDF (either bundled asset or a remote URL).
2. Taps a floating **"Add Signature"** button → draws a signature in a bottom sheet → confirms.
3. The signature appears as a **draggable, resizable overlay** on top of the PDF.
4. User can add **multiple** signatures, tap any of them to focus it (only the focused one shows handles + action bar), **duplicate** or **delete** via a floating action bar, and drag/resize until happy.
5. Tapping **Done** rasterizes the PDF, composites every signature at its correct page position, and opens the result in a preview page.

---

## 2. Why this approach (and why not true PDF annotation)

Flutter's open-source ecosystem has **no package that adds image content into an existing PDF page**:

- `pdf` (dart_pdf) **creates** PDFs from scratch but cannot modify existing ones.
- `pdfrx` / `pdfrx_engine` expose PDFium for rendering, text extraction, and page-level operations (rotate, reorder, merge), but no image-stamping API.
- Syncfusion, Nutrient/PSPDFKit, ComPDFKit all support true vector annotation but are paid (Syncfusion has a free community license with revenue/seat limits).

**Chosen approach: rasterize-and-rebuild.** For each page of the source PDF:

1. Render the page to a PNG at ~2× DPI with pdfrx.
2. Build a brand-new PDF with dart_pdf where each page's background is that PNG.
3. On pages that have signatures, stack `pw.Positioned` images on top of the background.

Trade-off: the output PDF loses searchable text and vector quality — it is effectively a series of images. For a signature-stamping flow this is acceptable. If you need to preserve text, use a paid SDK.

---

## 3. Packages

```yaml
# pubspec.yaml
dependencies:
  flutter:
    sdk: flutter
  signature: ^5.5.0      # draw signature with finger/stylus
  pdfrx: ^2.2.24         # PDF viewer + PDFium rendering + URL loading
  pdf: ^3.12.0           # build new PDF documents (dart_pdf)

flutter:
  uses-material-design: true
  assets:
    - asset/sample.pdf   # sample PDF (folder name is `asset`, not `assets`)
```

Initialize pdfrx in `main()` before `runApp`:

```dart
void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await pdfrxFlutterInitialize(dismissPdfiumWasmWarnings: true);
  runApp(const MyApp());
}
```

pdfrx's `PdfViewer` widget provides **pinch-to-zoom and pan for free** — you do not need to implement it yourself.

---

## 4. File layout

```
lib/
├── main.dart          # Home page with URL input + sample button
├── pdf_source.dart    # sealed class: PdfAssetSource | PdfUriSource
├── test_page.dart     # TestPage — viewer, overlays, state, coord mapping
└── pdf_stamper.dart   # stampSignaturesIntoPdf() — pure, no UI
```

---

## 5. PDF source abstraction (`pdf_source.dart`)

A Dart sealed class lets the viewer and stamper accept "asset or URL" without duplicate code paths:

```dart
sealed class PdfSource {
  const PdfSource();
  const factory PdfSource.asset(String path) = PdfAssetSource;
  const factory PdfSource.uri(Uri uri) = PdfUriSource;
  String get displayName;
}

class PdfAssetSource extends PdfSource {
  const PdfAssetSource(this.path);
  final String path;
  @override
  String get displayName => path.split('/').last;
}

class PdfUriSource extends PdfSource {
  const PdfUriSource(this.uri);
  final Uri uri;
  @override
  String get displayName => uri.pathSegments.lastOrNull ?? uri.toString();
}
```

Consumers use a `switch` expression to pick the right loader:

```dart
Widget _buildPdfViewer() => switch (widget.source) {
  PdfAssetSource(:final path) => PdfViewer.asset(path, controller: _pdfViewerController),
  PdfUriSource(:final uri)    => PdfViewer.uri(uri,   controller: _pdfViewerController),
};
```

---

## 6. State model for multiple stamps

Each placed signature is a `_Stamp`:

```dart
class _Stamp {
  _Stamp({required this.id, required this.bytes, required this.position, required this.size});
  final String id;        // stable widget key
  final Uint8List bytes;  // signature PNG (transparent background)
  Offset position;        // top-left in widget (Stack-local) pixels
  Size size;              // size in widget pixels
}
```

State lives in `TestPageState`:

```dart
final _pdfViewerController = PdfViewerController();
final List<_Stamp> _stamps = [];
int? _focusedIndex;     // which stamp shows handles + action bar
bool _isStamping = false;
int _nextStampId = 0;
```

Rules:

- `_stamps` grows every time the user confirms a new signature.
- Only the stamp at `_focusedIndex` renders handles and the action bar; all others render as static framed images.
- Tapping a non-focused stamp focuses it. Dragging an unfocused stamp does nothing (prevents accidental moves).
- Cancel/clear is per-stamp (via the delete icon); no global Cancel button.

---

## 7. Drawing the signature (bottom sheet)

Uses `signature: ^5.5.0`. Returns PNG bytes on Confirm.

```dart
Future<Uint8List?> _showSignatureSheet() {
  return showModalBottomSheet<Uint8List>(
    context: context,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    builder: (context) => const _SignatureBottomSheet(),
  );
}
```

Inside the sheet:

```dart
final _controller = SignatureController(
  penStrokeWidth: 2,
  penColor: Colors.black,
  exportBackgroundColor: Colors.transparent, // key: transparent PNG
);

// On Confirm:
final imageData = await _controller.toPngBytes();
Navigator.of(context).pop(imageData);
```

**Important**: use `exportBackgroundColor: Colors.transparent` so the signature composites cleanly over the PDF page.

### Aspect-ratio gotcha

The canvas of the signature widget is much wider than the stroke the user actually draws. If you stamp `toPngBytes()` directly into a fixed `Size(200, 100)` box, a vertical signature gets squished into a landscape rectangle.

**Fix**: decode the PNG to read its real pixel dimensions, derive the aspect ratio, and size the initial overlay from that:

```dart
import 'dart:ui' as ui;

Future<void> _onConfirmedSignature(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes);
  final frame = await codec.getNextFrame();
  final imgW = frame.image.width.toDouble();
  final imgH = frame.image.height.toDouble();
  frame.image.dispose();

  const double baseWidth = 200.0;
  final aspect = imgW / imgH;
  final initSize = Size(baseWidth, baseWidth / aspect);

  final screen = MediaQuery.of(context).size;
  setState(() {
    _stamps.add(_Stamp(
      id: 'stamp-${_nextStampId++}',
      bytes: bytes,
      position: Offset(
        screen.width / 2 - initSize.width / 2,
        screen.height / 2 - initSize.height / 2,
      ),
      size: initSize,
    ));
    _focusedIndex = _stamps.length - 1;
  });
}
```

Note: `signature` exports a **tight-crop of the actual strokes**, not the full canvas, so this aspect ratio reflects what was drawn.

---

## 8. The draggable/resizable overlay widget

This is the trickiest part. Requirements:

1. Single widget renders one stamp. The outer `Positioned` lives in the Scaffold body's `Stack` (sibling to the `PdfViewer`).
2. When unfocused: shows only a faint border + image. Tapping focuses it.
3. When focused: shows a thick border, four circular corner handles, and a floating **Material** action bar above it with **Duplicate** and **Delete** icon buttons.
4. **The image's on-screen rect must be exactly `stamp.position` / `stamp.size`** whether focused or not. Otherwise the stamp visually shifts when focus changes and the final stamped PDF ends up slightly off from where the user positioned it.
5. All four handles and the action bar must be **tappable** even when positioned outside the PDF page bounds.

### Layout strategy

The outer `Positioned` is **padded** on all sides to include the handles and (when focused) the action bar. Then the image `Positioned` inside is offset by those same paddings so it lands at exactly `stamp.position`.

Why padding and not `Clip.none` + negative offsets alone? A `Stack` with `clipBehavior: Clip.none` can *paint* children outside its bounds, but **hit-testing is bounded by the parent RenderBox's size**. So a handle at a negative offset paints fine but does nothing when tapped. The only fix is to make the parent box large enough to contain every tappable element.

```dart
class _SignatureOverlay extends StatelessWidget {
  static const double _handleSize    = 24.0;
  static const double _handleRadius  = _handleSize / 2;
  static const double _actionBarHeight = 44.0;
  static const double _actionBarGap  = 8.0;

  @override
  Widget build(BuildContext context) {
    final topExtra = isFocused
        ? (_handleRadius + _actionBarHeight + _actionBarGap)
        : _handleRadius;
    const double sideExtra  = _handleRadius;
    const double bottomExtra = _handleRadius;

    return Positioned(
      left:   stamp.position.dx - sideExtra,
      top:    stamp.position.dy - topExtra,
      width:  stamp.size.width  + sideExtra * 2,
      height: stamp.size.height + topExtra + bottomExtra,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          // 1. The image itself, anchored so it lands at stamp.position exactly.
          Positioned(
            left:   sideExtra,
            top:    topExtra,
            width:  stamp.size.width,
            height: stamp.size.height,
            child: GestureDetector(
              onTap: onTap,
              onPanUpdate: (d) { if (isFocused) onMove(d.delta); },
              child: Container(
                decoration: BoxDecoration(
                  border: Border.all(
                    color: isFocused
                        ? Theme.of(context).colorScheme.primary
                        : Colors.grey.shade500,
                    width: isFocused ? 2 : 1,
                  ),
                ),
                child: Image.memory(stamp.bytes, fit: BoxFit.fill),
              ),
            ),
          ),

          // 2. Focused-only: action bar floating above the image.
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
                    IconButton(icon: const Icon(Icons.copy),           onPressed: onDuplicate),
                    IconButton(icon: const Icon(Icons.delete_outline), onPressed: onDelete),
                  ],
                ),
              ),
            ),

            // 3. Focused-only: four corner resize handles, positioned so their
            //    centers sit on the image's corners.
            _buildHandle(Alignment.topLeft,     left: 0, top: topExtra - _handleRadius),
            _buildHandle(Alignment.topRight,    right: 0, top: topExtra - _handleRadius),
            _buildHandle(Alignment.bottomLeft,  left: 0, bottom: 0),
            _buildHandle(Alignment.bottomRight, right: 0, bottom: 0),
          ],
        ],
      ),
    );
  }
}
```

### Drag handler (move)

```dart
void _onOverlayMove(int index, Offset delta) {
  setState(() {
    _stamps[index].position += delta;
  });
}
```

### Resize handler — preserve aspect ratio

Only the horizontal drag delta is consumed; the vertical delta is derived from the original aspect so the stamp never stretches:

```dart
void _onOverlayResize(int index, Alignment corner, Offset delta) {
  setState(() {
    final s = _stamps[index];
    final aspect = s.size.width / s.size.height;

    double left   = s.position.dx;
    double top    = s.position.dy;
    double right  = left + s.size.width;
    double bottom = top  + s.size.height;

    final dw = delta.dx * corner.x;   // +x for right-side, -x for left-side
    final dh = dw / aspect;

    if (corner.x > 0) {
      right = left + s.size.width + dw;
    } else {
      left  = right - s.size.width - dw;
    }
    if (corner.y > 0) {
      bottom = top + s.size.height + dh;
    } else {
      top    = bottom - s.size.height - dh;
    }

    const double minSize = 40.0;
    if (right - left < minSize || bottom - top < minSize) return;

    s.position = Offset(left, top);
    s.size     = Size(right - left, bottom - top);
  });
}
```

Why corner handles instead of pinch-to-resize? pdfrx's viewer already owns pinch for zoom/pan. Competing gestures on the overlay would fight the viewer. Discrete drag handles avoid the conflict entirely.

### Duplicate / delete

```dart
void _duplicateStamp(int i) {
  setState(() {
    final s = _stamps[i];
    _stamps.add(_Stamp(
      id: 'stamp-${_nextStampId++}',
      bytes: s.bytes,
      position: s.position + const Offset(16, 16),
      size: s.size,
    ));
    _focusedIndex = _stamps.length - 1;
  });
}

void _deleteStamp(int i) {
  setState(() {
    _stamps.removeAt(i);
    _focusedIndex = null;
  });
}
```

---

## 9. Widget tree

```
Scaffold
├── AppBar: Text(source.displayName)
├── body: Stack
│   ├── _buildPdfViewer()              // pdfrx: pinch/zoom/pan built-in
│   ├── for each _stamp → _SignatureOverlay(isFocused: i == _focusedIndex)
│   └── if (_isStamping) → semi-transparent ColoredBox + CircularProgressIndicator
├── floatingActionButton: (if !_isStamping) FAB "Add Signature"
└── bottomNavigationBar:  (if _stamps.isNotEmpty) FilledButton "Done"
```

Each overlay is rendered with `key: ValueKey(stamp.id)` so Flutter preserves gesture state across reorders.

---

## 10. Coordinate mapping — widget pixels → PDF points

When Done is pressed, each stamp's widget-pixel rect must be converted into PDF-page coordinates (origin **bottom-left**, units **points at 72 DPI**).

Key pdfrx APIs used:

- `PdfViewerController.isReady` — guard before hit-testing.
- `getPdfPageHitTestResult(Offset local, {useDocumentLayoutCoordinates: false})` — from a widget-local point, return which page it's over and where.
- `PdfViewerController.value` — the current `Matrix4` transform applied to the document.
- `PdfViewerController.layout.pageLayouts[i]` — the document-space `Rect` of each page.
- `Rect.toPdfRect({required PdfPage page, required Size scaledPageSize})` — extension provided by pdfrx that converts a page-local `Rect` (top-left origin, screen units) into a `PdfRect` (bottom-left origin, PDF points), handling rotation correctly.

```dart
_StampTarget? _computePdfRectFor(_Stamp stamp) {
  if (!_pdfViewerController.isReady) return null;

  // 1. Find which page the stamp's CENTER is over.
  final center = stamp.position +
      Offset(stamp.size.width / 2, stamp.size.height / 2);
  final hit = _pdfViewerController.getPdfPageHitTestResult(
    center,
    useDocumentLayoutCoordinates: false,
  );
  if (hit == null) return null;

  final page       = hit.page;
  final pageNumber = page.pageNumber;
  final pageRect   = _pdfViewerController.layout.pageLayouts[pageNumber - 1];

  // 2. Invert the viewer's current transform to go from widget-local
  //    coordinates to document-space coordinates.
  final invMatrix = Matrix4.inverted(_pdfViewerController.value);
  final docTL = invMatrix.transformOffset(stamp.position);
  final docBR = invMatrix.transformOffset(
    stamp.position + Offset(stamp.size.width, stamp.size.height),
  );

  // 3. Subtract the page's document-space origin to get page-local coords.
  final pageLocalTL = docTL - pageRect.topLeft;
  final pageLocalBR = docBR - pageRect.topLeft;

  // 4. Let pdfrx convert page-local (top-left, screen) → PDF points (bottom-left).
  final scaledRect = Rect.fromLTRB(
    pageLocalTL.dx, pageLocalTL.dy, pageLocalBR.dx, pageLocalBR.dy,
  );
  final pdfRect = scaledRect.toPdfRect(page: page, scaledPageSize: pageRect.size);

  return _StampTarget(
    pageNumber: pageNumber,
    x:      pdfRect.left,
    y:      pdfRect.bottom,              // bottom-left origin
    width:  pdfRect.right - pdfRect.left,
    height: pdfRect.top - pdfRect.bottom,
  );
}
```

`_StampTarget` is a tiny value class with `pageNumber, x, y, width, height`.

### Gotchas

- **The outer overlay's `Positioned` rect and `stamp.position` must agree.** In an earlier iteration, the overlay's image was offset by `handleRadius` when unfocused and by `handleRadius + actionBarHeight` when focused. Result: each focus change visibly nudged the stamp ~12 px, and Done stamped the image at a slightly different position than what was shown. Fix: keep `stamp.position`/`stamp.size` = the actual image rect, and account for handle/action-bar space via outer padding as shown in section 8.
- **Use `useDocumentLayoutCoordinates: false`** when hit-testing from a widget-local point. If you pass `true` you need already-in-document coordinates.
- **Invert the viewer matrix every time** — the user can pinch-zoom before pressing Done.
- **Pick the center, not the top-left, for the hit test.** Otherwise a stamp whose top-left is on page 1 but body is on page 2 gets the wrong page.

---

## 11. The stamper (`pdf_stamper.dart`)

Pure function — no UI, no BuildContext.

```dart
class StampPlacement {
  const StampPlacement({
    required this.signaturePng,
    required this.pageNumber,   // 1-based
    required this.x, required this.y,       // PDF points, bottom-left origin
    required this.width, required this.height,
  });
  final Uint8List signaturePng;
  final int pageNumber;
  final double x, y, width, height;
}

Future<Uint8List> stampSignaturesIntoPdf({
  required PdfSource source,
  required List<StampPlacement> placements,
}) async {
  final pdfBytes = await _loadPdfBytes(source);
  final srcDoc = await pdfrx.PdfDocument.openData(pdfBytes);
  final outDoc = pw.Document();

  // Cache MemoryImages so a duplicated signature isn't re-decoded per page.
  final sigImageCache = <Uint8List, pw.MemoryImage>{};
  pw.MemoryImage sigImageFor(Uint8List bytes) =>
      sigImageCache.putIfAbsent(bytes, () => pw.MemoryImage(bytes));

  for (int i = 1; i <= srcDoc.pages.length; i++) {
    final page = srcDoc.pages[i - 1];

    // Render page at 2× DPI for a sharper background image.
    const double dpiScale = 2.0;
    final pdfImage = await page.render(
      fullWidth:  page.width  * dpiScale,
      fullHeight: page.height * dpiScale,
    );
    if (pdfImage == null) continue;

    final uiImage = await pdfImage.createImage();
    final byteData = await uiImage.toByteData(format: ui.ImageByteFormat.png);
    uiImage.dispose();
    pdfImage.dispose();
    if (byteData == null) continue;

    final bgImage = pw.MemoryImage(byteData.buffer.asUint8List());
    final pageFormat = PdfPageFormat(page.width, page.height);
    final pagePlacements = placements.where((p) => p.pageNumber == i).toList();

    if (pagePlacements.isEmpty) {
      outDoc.addPage(pw.Page(
        pageFormat: pageFormat,
        margin: pw.EdgeInsets.zero,
        build: (_) => pw.Image(bgImage, fit: pw.BoxFit.fill),
      ));
      continue;
    }

    outDoc.addPage(pw.Page(
      pageFormat: pageFormat,
      margin: pw.EdgeInsets.zero,
      build: (_) => pw.Stack(children: [
        pw.Positioned.fill(child: pw.Image(bgImage, fit: pw.BoxFit.fill)),
        for (final p in pagePlacements)
          pw.Positioned(
            left: p.x,
            bottom: p.y,  // dart_pdf uses bottom-left origin
            child: pw.SizedBox(
              width: p.width,
              height: p.height,
              child: pw.Image(sigImageFor(p.signaturePng), fit: pw.BoxFit.fill),
            ),
          ),
      ]),
    ));
  }

  srcDoc.dispose();
  return outDoc.save();
}

Future<Uint8List> _loadPdfBytes(PdfSource source) => switch (source) {
  PdfAssetSource(:final path) => _loadAsset(path),
  PdfUriSource(:final uri)    => _downloadUri(uri),
};

Future<Uint8List> _loadAsset(String path) async {
  final data = await rootBundle.load(path);
  return data.buffer.asUint8List();
}

Future<Uint8List> _downloadUri(Uri uri) async {
  // pdfrx already knows how to fetch over HTTP(S) with its own caching/headers.
  final doc = await pdfrx.PdfDocument.openUri(uri);
  final bytes = await doc.encodePdf();
  doc.dispose();
  return bytes;
}
```

### Important details

- **Imports use aliases** to avoid the `PdfDocument`/`Page`/etc name collisions between `pdf` and `pdfrx`:
  ```dart
  import 'package:pdf/widgets.dart' as pw;
  import 'package:pdfrx/pdfrx.dart' as pdfrx;
  ```
- **Background rendering at 2× DPI** is a quality/size trade-off. 3× looks sharper; memory cost scales quadratically.
- **`pw.BoxFit.fill`** is correct for both the background (fills the page exactly) and the signature (the overlay's widget rect and the `PdfRect` match aspect-wise, so no distortion).
- **dart_pdf `Positioned.bottom`** matches PDF's bottom-left origin; do not translate `y` yourself.
- **Caching `MemoryImage` per unique PNG** means a duplicated signature costs almost nothing extra.

---

## 12. Wiring Done → stamp → preview

```dart
Future<void> _onDone() async {
  if (_stamps.isEmpty) return;

  final placements = <StampPlacement>[];
  int skipped = 0;
  for (final stamp in _stamps) {
    final t = _computePdfRectFor(stamp);
    if (t == null) { skipped++; continue; }
    placements.add(StampPlacement(
      signaturePng: stamp.bytes,
      pageNumber:   t.pageNumber,
      x: t.x, y: t.y, width: t.width, height: t.height,
    ));
  }

  if (placements.isEmpty) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Please position at least one signature over the PDF.')),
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
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => _PdfPreviewPage(pdfBytes: stampedBytes),
    ));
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
```

Preview page is a dumb wrapper around `PdfViewer.data(bytes, sourceName: 'preview')`.

---

## 13. Gotchas summary (checklist)

- [ ] Call `pdfrxFlutterInitialize()` in `main()` before `runApp`.
- [ ] Use `exportBackgroundColor: Colors.transparent` in `SignatureController`.
- [ ] Decode the signature PNG with `ui.instantiateImageCodec` to get its real aspect ratio and use that for the initial overlay size — otherwise vertical signatures get squished.
- [ ] Lock resize to the original aspect ratio (use `delta.dx * corner.x` → `dh = dw / aspect`).
- [ ] Outer `Positioned` of the overlay **must include the handle/action-bar padding** — children outside the parent RenderBox are not hit-tested even with `Clip.none`.
- [ ] Image inside the overlay must be anchored so its screen rect = `stamp.position`/`stamp.size` exactly, regardless of focus state, otherwise focus changes visibly shift the stamp and Done stamps at the wrong location.
- [ ] Hit-test with the stamp's **center**, not top-left, when figuring out which page it's on.
- [ ] Invert `_pdfViewerController.value` at Done time — the user might have pinch-zoomed.
- [ ] Use `Rect.toPdfRect(page, scaledPageSize)` instead of rolling your own Y-flip — it handles page rotation too.
- [ ] Import `pdf` and `pdfrx` with aliases (`pw`, `pdfrx`) to avoid name collisions.
- [ ] When building the output, group placements by page number and render each page's Stack once.
- [ ] Cache `pw.MemoryImage` per unique signature PNG.
- [ ] Always `dispose()` the `PdfImage` and the `ui.Image` from `page.render()` — they hold native memory.

---

## 14. Porting notes for the mobile app

- The viewer/controller APIs (`PdfViewer.asset/.uri/.data`, `PdfViewerController`, `getPdfPageHitTestResult`, `toPdfRect`) are the same on Android, iOS, macOS, Windows, Linux, and web — pdfrx handles the platform-specific PDFium loading.
- On web, `PdfViewer.uri` needs CORS-enabled URLs; if your backend serves PDFs from a different origin, proxy or serve with proper headers.
- The stamping function is pure Dart and runs on any platform.
- If you need to save/share instead of preview, add `printing: ^5.14.3` and call `Printing.sharePdf(bytes: result, filename: 'signed.pdf')`.
- To persist stamped output, use `path_provider` to get the Documents directory and write `File(path).writeAsBytes(bytes)`.

---

## 15. What is intentionally NOT in this implementation

- No text/typed signatures — only hand-drawn.
- No signature library/reuse of a previously drawn signature.
- No free-form rotation of stamps.
- No undo/redo.
- No tap-on-background-to-deselect (would fight pdfrx's gesture arena; deletion is per-stamp via the action bar instead).
- No true PDF annotation (output is a rasterized-then-rebuilt PDF — see section 2).

Each of these can be added incrementally without changing the core architecture.
