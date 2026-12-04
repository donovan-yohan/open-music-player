import 'package:flutter/material.dart';

/// A local build and paint region inside the console's LayoutBuilder.
///
/// A repaint layer alone does not scope builds: a dirty descendant would still
/// schedule the console's outer layout callback and repaint its background.
/// Give each continuously edited control tight bounds where its size is fixed.
class DesktopQueueDjControlRegion extends StatelessWidget {
  const DesktopQueueDjControlRegion({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => RepaintBoundary(
        child: LayoutBuilder(builder: (context, constraints) => child),
      );
}
