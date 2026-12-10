import 'package:flutter/widgets.dart';
import '../../core/engine/signed_queue_browse.dart';

/// Publishes only actions from the currently rendered list. Rebuilds that
/// change no rows or selection refresh closures without advancing the token.
class DesktopDjBrowseInput {
  Object? _target, _list;
  int _firstTurnRevision = 0;
  int _revision = 0;
  SignedQueueBrowseOffer? offer;

  void retire() {
    _target = null;
    ++_revision;
    offer = null;
  }

  void publish(Object list, Object target,
      void Function(SignedQueueBrowseAction, int) handle) {
    if (_target != target || _list != list) {
      _target = target;
      ++_revision;
    }
    if (_list != list) {
      _list = list;
      _firstTurnRevision = _revision;
    }
    final revision = _revision, first = _firstTurnRevision;
    offer = (
      firstTurnRevision: first,
      revision: revision,
      dispatch: (action, steps) {
        if (_revision == revision) {
          handle(action, steps);
        } else if (action == SignedQueueBrowseAction.turn &&
            first == _firstTurnRevision) {
          // An in-flight detent still moves the current highlight, never a
          // retired list. No offer exists between retirement and rebuild.
          offer?.dispatch(action, steps);
        }
      }
    );
  }

  static int movedIndex(int index, int steps, int count) =>
      ((index < 0 && steps < 0 ? count : index) + steps).clamp(0, count - 1);

  // Browser rows have a common pitch. Move only when the target falls outside
  // the viewport; this does not focus, play or reselect a Queue occurrence.
  static void reveal(ScrollController controller, int index, double extent) {
    if (!controller.hasClients) return;
    final p = controller.position;
    if (!p.hasContentDimensions || p.maxScrollExtent <= 0) return;
    final top = extent * index, bottom = extent * (index + 1);
    if (top < p.pixels || bottom > p.pixels + p.viewportDimension) {
      controller.jumpTo((top < p.pixels ? top : bottom - p.viewportDimension)
          .clamp(0.0, p.maxScrollExtent));
    }
  }
}
