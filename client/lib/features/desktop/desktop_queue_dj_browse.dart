import 'package:flutter/widgets.dart';
import '../../core/engine/signed_queue_browse.dart';

/// Publishes only actions from the currently rendered list. Rebuilds that
/// change no rows or selection refresh closures without advancing the token.
class DesktopDjBrowseInput {
  Object? _target;
  int _revision = 0;
  SignedQueueBrowseOffer? offer;

  void retire() {
    _target = null;
    ++_revision;
    offer = null;
  }

  void publish(
      Object target, void Function(SignedQueueBrowseAction, int) handle) {
    if (_target != target) {
      _target = target;
      ++_revision;
    }
    final revision = _revision;
    offer = (
      revision: revision,
      dispatch: (action, steps) {
        if (_revision == revision) handle(action, steps);
      }
    );
  }

  static int movedIndex(int index, int steps, int count) =>
      ((index < 0 && steps < 0 ? count : index) + steps).clamp(0, count - 1);

  // Browser rows have a common pitch. Move only when the target falls outside
  // the viewport; this does not focus, play or reselect a Queue occurrence.
  static void reveal(ScrollController controller, int index, int count) {
    if (!controller.hasClients || count == 0) return;
    final p = controller.position;
    if (!p.hasContentDimensions || p.maxScrollExtent <= 0) return;
    final extent = (p.maxScrollExtent + p.viewportDimension) / count;
    final top = extent * index, bottom = extent * (index + 1);
    if (top < p.pixels || bottom > p.pixels + p.viewportDimension) {
      controller.jumpTo((top < p.pixels ? top : bottom - p.viewportDimension)
          .clamp(0.0, p.maxScrollExtent));
    }
  }
}
