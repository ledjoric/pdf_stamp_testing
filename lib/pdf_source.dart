/// Represents a PDF source — either a bundled asset or a remote URI.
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
