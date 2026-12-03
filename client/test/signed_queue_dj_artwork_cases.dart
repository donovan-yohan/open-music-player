part of 'signed_queue_core_test.dart';

const _artworkRows = [
  (title: 'Fixture Cyan', color: Color(0xff178a9a), slug: 'cyan'),
  (title: 'Fixture Rose', color: Color(0xffb94862), slug: 'rose'),
];

String _artworkUrl(String slug) => 'https://fixture.invalid/$slug.png';

List<Map<String, Object>> _artworkTracks({required bool library}) => [
      for (final (index, row) in _artworkRows.indexed)
        {
          'id': library ? 40 + index : 19,
          'title': row.title,
          'artist': 'Fixture Artist',
          'duration': 2,
          'duration_ms': 2000,
          'artwork_kind': 'cover_art',
          'artwork_url': _artworkUrl(row.slug),
        },
    ];

void _djArtworkCases(TestWidgetsFlutterBinding binding) {
  if (!_enabled) return;
  for (final library in [false, true]) {
    for (final (size, scale) in [
      (const Size(1440, 900), 1.0),
      (const Size(1280, 1000), 1.5),
    ]) {
      final tab = library ? 'Library' : 'Queue';
      testWidgets('desktop DJ $tab artwork is flush ($size, $scale)',
          (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await loadFlightFonts(tester);
        await _primeDjArtwork();

        final (f, api) = (await tester.runAsync(() async {
          final f = await _Fixture.create(binding, startPlaying: false);
          await f.state.playQueue(_artworkTracks(library: false));
          if (!library) return (f, null as ApiClient?);
          final storage = SecureStorage(tokenStorage: MemoryTokens());
          await storage.saveTokens(
              accessToken: 'fixture-art', refreshToken: 'fixture-refresh');
          final api = ApiClient(
              storage: storage,
              dio: mockQueueDio((request) async {
                expectSync(request.method, 'GET');
                expectSync(request.url.path, endsWith('/library'));
                return http.Response(
                    jsonEncode({
                      'tracks': _artworkTracks(library: true),
                      'total': _artworkRows.length,
                    }),
                    200);
              }));
          return (f, api);
        }))!;
        try {
          await _mountQueue(tester, f.state,
              api: api, auth: _LibraryRouteAuth(), theme: AppTheme.darkTheme);
          await _routeFrames(tester);
          await tester.tap(_rk('queue_dj_view_switch'));
          await _routeFrames(tester);
          if (library) {
            await tester
                .tap(find.widgetWithText(TextButton, tab).hitTestable());
          }
          final rows = [
            for (final row in _artworkRows)
              find.ancestor(
                  of: find.text(row.title),
                  matching: find.byType(SongListItem)),
          ];
          await _routeUntil(tester, () => rows.last.evaluate().isNotEmpty);
          await _routeCapture(tester, 'dj-${tab.toLowerCase()}-artwork-$scale');

          final rowRects = rows.map(tester.getRect).toList();
          final artRects = [
            for (final row in rows)
              tester.getRect(find.descendant(
                  of: row, matching: find.byType(TrackArtwork))),
          ];
          for (final (index, row) in rowRects.indexed) {
            final art = artRects[index];
            expect(
                art, Rect.fromLTWH(row.left, row.top, row.height, row.height),
                reason: '$tab artwork fills the row from its leading edge');
          }
          if (scale == 1) expect(rowRects.first.height, 56);
          expect(artRects.first.bottom, artRects.last.top);

          // Sample actual paint, not just boxes: one resting rule, on top of
          // two opaque covers, without a background pixel on either side.
          final boundary = tester.renderObject<RenderRepaintBoundary>(
              find.byKey(_routeRasterRoot));
          final seam = boundary.globalToLocal(artRects.last.topCenter);
          final rule =
              Theme.of(tester.element(rows.first)).colorScheme.outlineVariant;
          final pixels = (await tester.runAsync(() async {
            final image = await boundary.toImage();
            try {
              final rgba = (await image.toByteData())!;
              return [
                for (final dy in [-2, -1, 0])
                  rgba.getUint32(4 *
                      ((seam.dy.toInt() + dy) * image.width + seam.dx.toInt())),
              ];
            } finally {
              image.dispose();
            }
          }))!;
          int rgba(Color color) =>
              ((color.toARGB32() << 8) & 0xffffffff) | 0xff;
          expect(pixels, [
            rgba(_artworkRows.first.color),
            rgba(rule),
            rgba(_artworkRows.last.color)
          ]);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          debugDefaultTargetPlatformOverride = null;
        }
      });
    }
  }
}

// Seed Flutter's actual image cache with synthetic opaque pixels; the route
// still uses TrackArtwork and its normal renderer without network or disk I/O.
Future<void> _primeDjArtwork() async {
  final cache = PaintingBinding.instance.imageCache;
  for (final row in _artworkRows) {
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawColor(row.color, BlendMode.src);
    final picture = recorder.endRecording();
    final image = picture.toImageSync(112, 112);
    picture.dispose();
    addTearDown(image.dispose);
    final url = _artworkUrl(row.slug);
    final providers = [
      CachedNetworkImageProvider(url),
      CachedNetworkImageProvider(url, cacheKey: 'cover_art:$url'),
    ];
    // Prime both the inherited thumbnail decoder and the two row pitches.
    for (final decoder in <ImageProvider>[
      ResizeImage(NetworkImage(url), width: 96, height: 96),
      for (final provider in providers)
        for (final size in [80, 112, 136])
          ResizeImage(provider, width: size, height: size),
    ]) {
      final key = await decoder.obtainKey(ImageConfiguration.empty);
      cache.putIfAbsent(
          key,
          () => OneFrameImageStreamCompleter(
              Future.value(ImageInfo(image: image.clone()))));
      addTearDown(() => cache.evict(key));
    }
  }
}
