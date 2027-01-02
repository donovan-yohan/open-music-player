import 'dart:math' as math;
import 'dart:ui' show SemanticsRole;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/api/catalog_api.dart';
import '../../shared/models/track.dart' show TrackArtworkKind;
import '../../shared/widgets/now_playing_row.dart';
import '../../shared/widgets/song_list_item.dart';
import '../../shared/widgets/track_artwork.dart';
import 'discover_copy.dart';

/// The same width at which the shell adopts its desktop layout.
bool discoverWide(BuildContext context) =>
    MediaQuery.sizeOf(context).width >= 960;

/// Large text leaves no room for a length column beside the words.
bool discoverLargeText(BuildContext context) =>
    MediaQuery.textScalerOf(context).scale(1) >= 1.3;

/// Colour roles of this family, resolved from the app's own scheme.
class DiscoverColors {
  DiscoverColors.of(BuildContext context) : _theme = Theme.of(context);
  final ThemeData _theme;
  ColorScheme get _scheme => _theme.colorScheme;
  Color get page => _theme.scaffoldBackgroundColor;
  Color get raised => _scheme.primaryContainer;
  Color get band =>
      _theme.brightness == Brightness.dark ? _scheme.surface : raised;
  Color get ink => _scheme.onSurface;
  Color get muted => _scheme.onSurfaceVariant;
  Color get line => _scheme.outlineVariant;
  Color get accent => _scheme.primary;
  Color get onAccent => _scheme.onPrimary;
  Color get focus => _scheme.secondary;
}

/// Type roles. Sizes follow the media row, with the theme's own family.
class DiscoverText {
  DiscoverText.of(BuildContext context)
      : _base = Theme.of(context).textTheme.bodyMedium!,
        _colors = DiscoverColors.of(context);
  final TextStyle _base;
  final DiscoverColors _colors;
  TextStyle get title => _base.copyWith(
      color: _colors.ink,
      fontSize: 15,
      height: 1.4,
      fontWeight: FontWeight.w600);
  TextStyle get fact =>
      _base.copyWith(color: _colors.muted, fontSize: 12.5, height: 1.45);
  TextStyle get status =>
      fact.copyWith(color: _colors.ink, fontWeight: FontWeight.w600);
  TextStyle get body => _base.copyWith(color: _colors.ink, fontSize: 16);
  TextStyle get heading =>
      fact.copyWith(fontSize: 12.5, fontWeight: FontWeight.w600);
  TextStyle get sheetTitle => _base.copyWith(
      color: _colors.ink,
      fontSize: 20,
      height: 1.25,
      fontWeight: FontWeight.w600);
  TextStyle get length => _base.copyWith(
      color: _colors.muted,
      fontFamily: 'IBM Plex Mono',
      fontSize: 12,
      height: 1.5,
      fontFeatures: const [FontFeature.tabularFigures()]);
}

/// Covers in the order to try them. A cover the archive does not have is not
/// asked for again. The tile is drawn first and never changes size.
class DiscoverCover extends StatefulWidget {
  const DiscoverCover(this.urls, {super.key, this.icon = Icons.music_note});
  final List<String> urls;
  final IconData icon;

  static final _missing = <String>{};
  @visibleForTesting
  static void forgetMissing() => _missing.clear();

  static List<String> forRelease(ReleaseGroupId? group,
          {String? edition, int size = 250}) =>
      [
        if (edition != null) edition,
        if (group != null)
          'https://coverartarchive.org/release-group/${group.value}/front-$size'
      ];

  @override
  State<DiscoverCover> createState() => _DiscoverCoverState();
}

class _DiscoverCoverState extends State<DiscoverCover> {
  @override
  Widget build(BuildContext context) {
    final colors = DiscoverColors.of(context);
    final url = widget.urls
        .where((url) => !DiscoverCover._missing.contains(url))
        .firstOrNull;
    return ExcludeSemantics(
        child: ColoredBox(
            color: colors.raised,
            child: url == null
                ? Center(child: Icon(widget.icon, color: colors.muted))
                : TrackArtwork(
                    url: url,
                    kind: TrackArtworkKind.releaseCover,
                    width: null,
                    height: null,
                    borderRadius: BorderRadius.zero,
                    fadeIn: MediaQuery.disableAnimationsOf(context)
                        ? Duration.zero
                        : const Duration(milliseconds: 160),
                    onFailed: () {
                      DiscoverCover._missing.add(url);
                      if (mounted) setState(() {});
                    })));
  }
}

/// Whether the last thing used was a keyboard. A focus rule helps someone who
/// moves by keys and only distracts someone with a mouse.
abstract final class DiscoverInput {
  static bool get keys => _keys;
  static bool _keys = false, _listening = false;

  static void listen() {
    HardwareKeyboard.instance
      ..removeHandler(_key)
      ..addHandler(_key);
    if (_listening) return;
    _listening = true;
    GestureBinding.instance.pointerRouter.addGlobalRoute(_pointer);
  }

  static bool _key(KeyEvent event) {
    if (event is KeyDownEvent) _keys = true;
    return false;
  }

  static void _pointer(PointerEvent event) {
    if (event is PointerDownEvent) _keys = false;
  }
}

/// A tappable area with this family's hover fill and focus rule.
class DiscoverTap extends StatefulWidget {
  const DiscoverTap(
      {super.key, required this.child, required this.onTap, this.focusNode});
  final Widget child;
  final VoidCallback? onTap;
  final FocusNode? focusNode;
  @override
  State<DiscoverTap> createState() => _DiscoverTapState();
}

class _DiscoverTapState extends State<DiscoverTap> {
  FocusNode? _own;
  FocusNode get _node => widget.focusNode ?? (_own ??= FocusNode());
  late FocusNode _watched;
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _watched = _node..addListener(_moved);
  }

  @override
  void didUpdateWidget(DiscoverTap old) {
    super.didUpdateWidget(old);
    if (_watched == _node) return;
    _watched.removeListener(_moved);
    _watched = _node..addListener(_moved);
  }

  // A control inside the area has a rule of its own.
  void _moved() {
    final focused = _node.hasPrimaryFocus && DiscoverInput.keys;
    if (focused != _focused && mounted) setState(() => _focused = focused);
  }

  @override
  void dispose() {
    _watched.removeListener(_moved);
    _own?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = DiscoverColors.of(context);
    return InkWell(
        onTap: widget.onTap,
        focusNode: _node,
        canRequestFocus: widget.onTap != null,
        hoverColor: colors.raised,
        focusColor: Colors.transparent,
        child: DecoratedBox(
            position: DecorationPosition.foreground,
            decoration: _focused
                ? BoxDecoration(
                    border: Border.all(color: colors.focus, width: 2))
                : const BoxDecoration(),
            child: widget.child));
  }
}

/// One neutral, unboxed action. The tooltip says the action and the spoken
/// name also says what it acts on.
class DiscoverIconButton extends StatelessWidget {
  const DiscoverIconButton(
      {super.key,
      required this.icon,
      required this.tooltip,
      String? label,
      this.onPressed,
      this.focusNode,
      this.color})
      : label = label ?? tooltip;
  final IconData icon;
  final String tooltip, label;
  final VoidCallback? onPressed;
  final FocusNode? focusNode;
  final Color? color;

  @override
  Widget build(BuildContext context) => Tooltip(
      message: tooltip,
      excludeFromSemantics: true,
      child: IconButton(
          focusNode: focusNode,
          onPressed: onPressed,
          style: discoverCellStyle(context, color: color),
          icon: Icon(icon, semanticLabel: label)));
}

ButtonStyle discoverCellStyle(BuildContext context,
    {Color? color, Size size = const Size.square(48)}) {
  final colors = DiscoverColors.of(context);
  return ButtonStyle(
      fixedSize: WidgetStatePropertyAll(size),
      minimumSize: WidgetStatePropertyAll(size),
      iconSize: const WidgetStatePropertyAll(24),
      padding: const WidgetStatePropertyAll(EdgeInsets.zero),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      shape: const WidgetStatePropertyAll(RoundedRectangleBorder()),
      overlayColor: const WidgetStatePropertyAll(Colors.transparent),
      foregroundColor: WidgetStateProperty.resolveWith((states) =>
          states.contains(WidgetState.disabled)
              ? Theme.of(context).disabledColor
              : color ?? colors.ink),
      backgroundColor: WidgetStateProperty.resolveWith((states) =>
          states.contains(WidgetState.hovered) ||
                  states.contains(WidgetState.pressed)
              ? colors.raised
              : Colors.transparent),
      side: WidgetStateProperty.resolveWith((states) =>
          states.contains(WidgetState.focused) && DiscoverInput.keys
              ? BorderSide(color: colors.focus, width: 2)
              : BorderSide.none));
}

/// A cell that only reports: saved, or working.
class DiscoverStatusCell extends StatelessWidget {
  const DiscoverStatusCell.saved(this.label, {super.key}) : busy = false;
  const DiscoverStatusCell.busy(this.label, {super.key}) : busy = true;
  final String label;
  final bool busy;
  @override
  Widget build(BuildContext context) => Semantics(
      // A node of its own. A spinner that joins its row changes the row's role,
      // and on the web that puts the buttons of the row above on top of it.
      container: true,
      excludeSemantics: true,
      label: label,
      image: !busy,
      child: SizedBox.square(
          dimension: 48,
          child: Center(
              child: busy
                  ? const SizedBox.square(
                      dimension: 20,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : Icon(Icons.check,
                      color: DiscoverColors.of(context).accent))));
}

/// The one row grid: cover, words, then fixed columns. Columns keep their
/// place when empty so a list reads straight down.
class DiscoverRow extends StatelessWidget {
  const DiscoverRow(
      {super.key,
      required this.cover,
      required this.title,
      required this.label,
      this.lines = const [],
      this.wideLines,
      this.column,
      this.length,
      this.note,
      this.status,
      this.actions = const [],
      this.trackId,
      this.focusNode,
      this.onTap});
  final Widget cover;
  final String title, label;

  /// Facts under the title on a phone, one per line.
  final List<String> lines;

  /// Facts under the title on desktop, where [column] and [length] have their
  /// own places.
  final List<String>? wideLines;
  final String? column, length;

  /// Version text. It may be cut, unless a [status] shares its line.
  final String? note;
  final String? status;
  final List<Widget> actions;
  final String? trackId;
  final FocusNode? focusNode;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final wide = discoverWide(context);
    final text = DiscoverText.of(context);
    final facts = (wide ? wideLines ?? lines : lines)
        .where((line) => line.isNotEmpty)
        .toList();
    final last = [
      if (!wide && length != null) TextSpan(text: length),
      if (note != null) TextSpan(text: note),
      if (status != null) TextSpan(text: status, style: text.status),
    ];
    final row = LayoutBuilder(builder: (context, size) {
      return SongListItem(
          fullRowArtwork: true,
          actionCells: true,
          focusNode: focusNode,
          onTap: onTap,
          leading: cover,
          title: Semantics(
              label: label,
              excludeSemantics: true,
              child: SongRowTitle(title,
                  style: text.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis)),
          subtitle: facts.isEmpty && last.isEmpty
              ? null
              : ExcludeSemantics(
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                      for (final fact in facts)
                        Text(fact,
                            style: text.fact,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis),
                      if (last.isNotEmpty)
                        Text.rich(
                            TextSpan(children: [
                              for (final (i, span) in last.indexed) ...[
                                if (i > 0) const TextSpan(text: ' · '),
                                span
                              ]
                            ]),
                            style: text.fact,
                            // A status must be read whole, with the version
                            // text it stands beside.
                            maxLines: status == null ? 1 : null,
                            overflow: status == null
                                ? TextOverflow.ellipsis
                                : TextOverflow.visible),
                    ])),
          trailing: Row(mainAxisSize: MainAxisSize.min, children: [
            if (wide && column != null)
              ExcludeSemantics(
                  child: SizedBox(
                      width: size.maxWidth * .3,
                      child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          child: Text(column!,
                              style: text.fact,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis)))),
            if (wide && length != null)
              ExcludeSemantics(
                  child: ConstrainedBox(
                      constraints: const BoxConstraints(minWidth: 72),
                      child: Padding(
                          padding: const EdgeInsets.only(right: 12),
                          child: Text(length!,
                              style: text.length,
                              textAlign: TextAlign.right)))),
            ...actions,
          ]));
    });
    return trackId == null ? row : NowPlayingRow(trackId: trackId, child: row);
  }
}

/// A row that does something other than open a song, release or artist.
class DiscoverActionRow extends StatelessWidget {
  const DiscoverActionRow(
      {super.key,
      required this.icon,
      required this.title,
      this.label,
      this.detail,
      this.onTap});
  final IconData icon;
  final String title;
  final String? label, detail;
  final VoidCallback? onTap;
  @override
  Widget build(BuildContext context) {
    final colors = DiscoverColors.of(context);
    final text = DiscoverText.of(context);
    return SongListItem(
        fullRowArtwork: true,
        actionCells: true,
        onTap: onTap,
        leading: ColoredBox(
            color: colors.band,
            child: ExcludeSemantics(child: Icon(icon, color: colors.accent))),
        title: Semantics(
            label: label ?? title,
            excludeSemantics: true,
            child: Padding(
                padding: const EdgeInsets.only(right: 16),
                child: Text(title,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: text.title.copyWith(color: colors.accent)))),
        subtitle: detail == null
            ? null
            : ExcludeSemantics(child: Text(detail!, style: text.fact)));
  }
}

/// Something did not work, or there is nothing. Retry sits where it failed.
class DiscoverNotice extends StatelessWidget {
  const DiscoverNotice(this.message,
      {super.key, this.retry, this.retryLabel, this.action});
  final String message;
  final VoidCallback? retry;
  final String? retryLabel, action;
  @override
  Widget build(BuildContext context) {
    final colors = DiscoverColors.of(context);
    return DecoratedBox(
        decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: colors.line))),
        child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 56),
            child: Padding(
                padding: EdgeInsetsDirectional.only(
                    start: discoverWide(context) ? 16 : 20, end: 4),
                child: Row(children: [
                  Expanded(
                      child: Semantics(
                          liveRegion: true,
                          child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 12),
                              child: Text(message,
                                  style: DiscoverText.of(context)
                                      .body
                                      .copyWith(fontSize: 15))))),
                  if (retry != null)
                    DiscoverTextButton(action ?? DiscoverCopy.retry,
                        label: retryLabel, onPressed: retry),
                ]))));
  }
}

class DiscoverTextButton extends StatelessWidget {
  const DiscoverTextButton(this.text,
      {super.key, this.label, required this.onPressed, this.icon});
  final String text;
  final String? label;
  final IconData? icon;
  final VoidCallback? onPressed;
  @override
  Widget build(BuildContext context) {
    final colors = DiscoverColors.of(context);
    return TextButton(
        onPressed: onPressed,
        style: discoverCellStyle(context, color: colors.accent).copyWith(
            fixedSize: const WidgetStatePropertyAll(null),
            maximumSize: const WidgetStatePropertyAll(Size.infinite),
            padding: const WidgetStatePropertyAll(
                EdgeInsets.symmetric(horizontal: 12)),
            textStyle: WidgetStatePropertyAll(DiscoverText.of(context).title)),
        child: Semantics(
            label: label ?? text,
            excludeSemantics: true,
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              if (icon != null) ...[
                Icon(icon, size: 22),
                const SizedBox(width: 6)
              ],
              Flexible(child: Text(text)),
            ])));
  }
}

/// Rows of the real size, so nothing shifts when the answer replaces them.
class DiscoverSkeleton extends StatefulWidget {
  const DiscoverSkeleton(
      {super.key, required this.label, this.rows = 8, this.extent});
  final String label;
  final int rows;
  final double? extent;
  @override
  State<DiscoverSkeleton> createState() => _DiscoverSkeletonState();
}

class _DiscoverSkeletonState extends State<DiscoverSkeleton>
    with SingleTickerProviderStateMixin {
  late final _pulse = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 900), value: 1);
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _pulse.value = 1;
    } else if (!_pulse.isAnimating) {
      _pulse.repeat(reverse: true, min: .45, max: 1);
    }
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = DiscoverColors.of(context);
    final extent = widget.extent ?? SongListItem.fullArtworkExtent(context);
    Widget bar(double width, double height) => FractionallySizedBox(
        widthFactor: width,
        alignment: Alignment.centerLeft,
        child:
            ColoredBox(color: colors.raised, child: SizedBox(height: height)));
    return Semantics(
        label: widget.label,
        liveRegion: true,
        excludeSemantics: true,
        container: true,
        child: FadeTransition(
            opacity: _pulse,
            child: Column(children: [
              for (var i = 0; i < widget.rows; i++)
                DecoratedBox(
                    decoration: BoxDecoration(
                        border: Border(bottom: BorderSide(color: colors.line))),
                    child: SizedBox(
                        height: extent,
                        child: Row(children: [
                          ColoredBox(
                              color: colors.band,
                              child: SizedBox.square(dimension: extent)),
                          const SizedBox(width: 8),
                          Expanded(
                              child: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                bar(const [.48, .3, .4, .26][i % 4], 12),
                                const SizedBox(height: 8),
                                bar(const [.3, .2, .24, .18][i % 4], 8),
                              ])),
                        ])))
            ])));
  }
}

/// One tab strip for the search, the release filters and the providers.
class DiscoverTabs<T> extends StatelessWidget {
  const DiscoverTabs(
      {super.key,
      required this.tabs,
      required this.selected,
      required this.onSelected});
  final List<DiscoverTab<T>> tabs;
  final T selected;
  final ValueChanged<T> onSelected;
  @override
  Widget build(BuildContext context) {
    final colors = DiscoverColors.of(context);
    return DecoratedBox(
        decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: colors.line))),
        child: SizedBox(
            width: double.infinity,
            child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Semantics(
                    role: SemanticsRole.tabBar,
                    container: true,
                    explicitChildNodes: true,
                    child: Row(children: [
                      for (final tab in tabs)
                        _TabCell(
                            key: ValueKey('discover_tab_${tab.label}'),
                            tab: tab,
                            selected: tab.value == selected,
                            onTap: () => onSelected(tab.value))
                    ])))));
  }
}

class DiscoverTab<T> {
  const DiscoverTab(this.value, this.label, {this.spoken, this.alert = false});
  final T value;
  final String label;
  final String? spoken;
  final bool alert;
}

class _TabCell<T> extends StatefulWidget {
  const _TabCell(
      {super.key,
      required this.tab,
      required this.selected,
      required this.onTap});
  final DiscoverTab<T> tab;
  final bool selected;
  final VoidCallback onTap;
  @override
  State<_TabCell<T>> createState() => _TabCellState<T>();
}

class _TabCellState<T> extends State<_TabCell<T>> {
  @override
  void didUpdateWidget(_TabCell<T> old) {
    super.didUpdateWidget(old);
    if (widget.selected && !old.selected) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) Scrollable.ensureVisible(context, alignment: .5);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = DiscoverColors.of(context);
    final wide = discoverWide(context);
    return Semantics(
        role: SemanticsRole.tab,
        selected: widget.selected,
        label: widget.tab.spoken ?? widget.tab.label,
        container: true,
        child: DiscoverTap(
            onTap: widget.onTap,
            child: Container(
                constraints: const BoxConstraints(minHeight: 48),
                padding: EdgeInsets.symmetric(horizontal: wide ? 16 : 20),
                decoration: BoxDecoration(
                    color: widget.selected ? colors.band : null,
                    border: Border(
                        right: BorderSide(color: colors.line),
                        bottom: BorderSide(
                            width: 2,
                            color: widget.selected
                                ? colors.accent
                                : Colors.transparent))),
                alignment: Alignment.center,
                child: ExcludeSemantics(
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                  Text(widget.tab.label,
                      style: DiscoverText.of(context).fact.copyWith(
                          fontSize: wide ? 14 : 12.5,
                          color: widget.selected ? colors.ink : colors.muted)),
                  if (widget.tab.alert) ...[
                    const SizedBox(width: 6),
                    Icon(Icons.error_outline,
                        size: 16, color: Theme.of(context).colorScheme.error)
                  ],
                ])))));
  }
}

class DiscoverHeading extends StatelessWidget {
  const DiscoverHeading(this.text, {super.key});
  final String text;
  @override
  Widget build(BuildContext context) {
    final colors = DiscoverColors.of(context);
    return Semantics(
        header: true,
        child: Container(
            constraints: const BoxConstraints(minHeight: 48),
            width: double.infinity,
            alignment: AlignmentDirectional.centerStart,
            padding: EdgeInsets.symmetric(
                horizontal: discoverWide(context) ? 16 : 20, vertical: 8),
            decoration: BoxDecoration(
                color: colors.band,
                border: Border(bottom: BorderSide(color: colors.line))),
            child: Text(text, style: DiscoverText.of(context).heading)));
  }
}

/// The header strip whose field lines up with the rows under it.
class DiscoverField extends StatelessWidget {
  const DiscoverField(
      {super.key,
      this.fieldKey,
      required this.controller,
      this.focusNode,
      required this.hint,
      this.label,
      this.leadWidth,
      this.maxHintLines = 1,
      this.minHeight = 56,
      required this.onChanged,
      this.onSubmitted,
      required this.onClear});
  final Key? fieldKey;
  final TextEditingController controller;
  final FocusNode? focusNode;
  final String hint;
  final String? label;
  final double? leadWidth;
  final int maxHintLines;
  final double minHeight;
  final ValueChanged<String> onChanged;
  final ValueChanged<String>? onSubmitted;
  final VoidCallback onClear;
  @override
  Widget build(BuildContext context) {
    final colors = DiscoverColors.of(context);
    final text = DiscoverText.of(context);
    InputBorder rule(Color color, [double width = 1]) => OutlineInputBorder(
        borderRadius: BorderRadius.zero,
        borderSide: BorderSide(color: color, width: width));
    return DecoratedBox(
        decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: colors.line))),
        child: ValueListenableBuilder(
            valueListenable: controller,
            builder: (context, value, _) => Semantics(
                label: value.text.isEmpty ? label : null,
                child: TextField(
                    key: fieldKey,
                    controller: controller,
                    focusNode: focusNode,
                    textAlignVertical: TextAlignVertical.center,
                    // Enter puts a phone's keyboard away. Where there is a real
                    // one it only submits: an action that ends the editing takes
                    // the focus out of the field, and Tab starts over.
                    textInputAction: const {
                      TargetPlatform.android,
                      TargetPlatform.iOS
                    }.contains(defaultTargetPlatform)
                        ? TextInputAction.search
                        : TextInputAction.unspecified,
                    onChanged: onChanged,
                    onSubmitted: onSubmitted,
                    style: text.body,
                    decoration: InputDecoration(
                        filled: false,
                        isDense: true,
                        hintText: hint,
                        hintMaxLines: maxHintLines,
                        hintStyle: text.body.copyWith(color: colors.muted),
                        contentPadding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 16),
                        constraints: BoxConstraints(minHeight: minHeight),
                        prefixIcon:
                            Icon(Icons.search, size: 24, color: colors.muted),
                        prefixIconConstraints: BoxConstraints(
                            minWidth: leadWidth ??
                                SongListItem.fullArtworkExtent(context),
                            minHeight: 48),
                        suffixIconConstraints:
                            const BoxConstraints(minWidth: 48, minHeight: 48),
                        suffixIcon: value.text.isEmpty
                            ? null
                            : DiscoverIconButton(
                                icon: Icons.close,
                                tooltip: DiscoverCopy.clearSearch,
                                onPressed: onClear),
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: rule(colors.focus, 2))))));
  }
}

/// Back, name and, when known, what tells this artist from others.
PreferredSizeWidget discoverBar(BuildContext context,
    {String? title,
    String? detail,
    String? spoken,
    required VoidCallback onBack,
    List<Widget> actions = const []}) {
  final colors = DiscoverColors.of(context);
  final text = DiscoverText.of(context);
  final wide = discoverWide(context);
  final height =
      56.0 * math.max(1, MediaQuery.textScalerOf(context).scale(1) * .9);
  return PreferredSize(
      preferredSize: Size.fromHeight(height),
      child: SafeArea(
          bottom: false,
          child: Container(
              height: height,
              decoration: BoxDecoration(
                  color: colors.page,
                  border: Border(bottom: BorderSide(color: colors.line))),
              child: Row(children: [
                SizedBox(
                    width: wide ? 56 : 72,
                    child: Center(
                        child: DiscoverIconButton(
                            icon: Icons.arrow_back,
                            tooltip: DiscoverCopy.back,
                            onPressed: onBack))),
                Expanded(
                    child: title == null
                        ? const SizedBox.shrink()
                        : Semantics(
                            header: true,
                            label:
                                spoken ?? DiscoverCopy.spoken([title, detail]),
                            excludeSemantics: true,
                            child: Padding(
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 8),
                                child: Column(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: wide
                                              ? text.title
                                                  .copyWith(fontSize: 18)
                                              : text.title),
                                      if (detail != null)
                                        Text(detail,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: text.fact),
                                    ])))),
                ...actions,
              ]))));
}
