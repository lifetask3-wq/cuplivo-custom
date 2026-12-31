/// Strict sandbox policy for local HTML previews.
///
/// Prevents untrusted or AI-generated HTML from navigating to external URLs,
/// local files, app intents, or making background network requests.
final class HtmlPreviewSandbox {
  HtmlPreviewSandbox._();

  static const String strictCsp =
      "default-src 'none'; "
      "style-src 'unsafe-inline'; "
      "script-src 'unsafe-inline'; "
      "img-src data: blob:; "
      "font-src data:; "
      "form-action 'none'; "
      "base-uri 'none';";

  static const String _cspMetaTag =
      '<meta http-equiv="Content-Security-Policy" content="$strictCsp">';

  static final RegExp _commentPattern = RegExp(
    r'<!--.*?(?:-->|$)',
    dotAll: true,
  );
  static final RegExp _headTagPattern = RegExp(
    r'<head\b[^>]*>',
    caseSensitive: false,
  );
  static final RegExp _htmlTagPattern = RegExp(
    r'<html\b[^>]*>',
    caseSensitive: false,
  );
  static final RegExp _doctypePattern = RegExp(
    r'^\s*<!doctype\b[^>]*>',
    caseSensitive: false,
  );

  /// Allowlist for top-level WebView navigation inside HTML previews.
  /// Only about:blank (the document origin of loadHtmlString) is permitted.
  static bool isAllowedNavigationUrl(String rawUrl) {
    final trimmed = rawUrl.trim().toLowerCase();
    return trimmed == 'about:blank' || trimmed.startsWith('about:blank#');
  }

  /// Finds the first match of [pattern] in [html] that does not start inside an
  /// HTML comment (`<!-- ... -->`).
  static RegExpMatch? _findFirstOutsideComments(String html, RegExp pattern) {
    final commentRanges = <(int, int)>[
      for (final m in _commentPattern.allMatches(html)) (m.start, m.end),
    ];
    for (final match in pattern.allMatches(html)) {
      var insideComment = false;
      for (final (start, end) in commentRanges) {
        if (match.start >= start && match.start < end) {
          insideComment = true;
          break;
        }
        if (start > match.start) break;
      }
      if (!insideComment) return match;
    }
    return null;
  }

  /// Injects our strict outbound-blocking CSP into an HTML document while
  /// ignoring tags hidden inside HTML comments (`<!-- <head> -->`).
  static String applyStrictCsp(String html) {
    final headMatch = _findFirstOutsideComments(html, _headTagPattern);
    if (headMatch != null) {
      return html.replaceRange(
        headMatch.end,
        headMatch.end,
        '\n$_cspMetaTag\n',
      );
    }
    final htmlMatch = _findFirstOutsideComments(html, _htmlTagPattern);
    if (htmlMatch != null) {
      return html.replaceRange(
        htmlMatch.end,
        htmlMatch.end,
        '\n<head>$_cspMetaTag</head>\n',
      );
    }
    final doctypeMatch = _doctypePattern.firstMatch(html);
    if (doctypeMatch != null) {
      return html.replaceRange(
        doctypeMatch.end,
        doctypeMatch.end,
        '\n$_cspMetaTag\n',
      );
    }
    return '$_cspMetaTag\n$html';
  }
}
