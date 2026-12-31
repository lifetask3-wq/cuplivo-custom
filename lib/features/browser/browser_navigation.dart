import 'package:flutter/material.dart';

/// User-facing in-app browser is disabled in this custom build.
/// AI browser tools continue to use BrowserService directly in the background.
Future<void> openBrowserPage(
  BuildContext context, {
  String? conversationId,
  String? assistantId,
  String? tabId,
  String? url,
  bool fullPage = false,
}) async {}
