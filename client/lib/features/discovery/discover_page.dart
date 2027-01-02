import 'package:flutter/material.dart';

import '../../core/api/catalog_api.dart';
import 'add_strip.dart';
import 'catalog_rows.dart' show CatalogNotice;

/// The frame of an artist or release page. Another account never sees what
/// this one opened.
class DiscoverPage extends StatelessWidget {
  const DiscoverPage(
      {super.key,
      required this.api,
      required this.bar,
      required this.child,
      this.onBack});
  final CatalogApi api;
  final PreferredSizeWidget bar;
  final Widget child;

  /// Set while Back has something to close on the page itself.
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
      listenable: api.scope.changes,
      builder: (context, _) => !api.isCurrent
          ? Scaffold(
              appBar: AppBar(), body: const CatalogNotice('Sign in again'))
          : PopScope(
              canPop: onBack == null,
              onPopInvokedWithResult: (popped, _) {
                if (!popped) onBack?.call();
              },
              child: Scaffold(
                  appBar: bar, body: AddStripHost(api: api, child: child))));
}
