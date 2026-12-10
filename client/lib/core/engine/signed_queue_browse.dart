/// A rendered DJ browser target. The native poll echoes this revision; a new
/// tab, search, row or source grant cannot borrow a preceding physical press.
enum SignedQueueBrowseAction { turn, open, nextTab, loadA, loadB }

typedef SignedQueueBrowseOffer = ({
  int revision,
  void Function(SignedQueueBrowseAction action, int steps) dispatch
});
