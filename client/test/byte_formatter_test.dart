import 'package:flutter_test/flutter_test.dart';
import 'package:open_music_player/shared/formatters/byte_formatter.dart';

void main() {
  test('source comparisons use the same decimal sizes as Android', () {
    expect(formatSourceSize(999), '1.00 KB');
    expect(formatSourceSize(1), '1 B');
    expect(formatSourceSize(1024), '1.0 KB');
    expect(formatSourceSize(7325160), '7.3 MB');
    expect(formatSourceSize(20941289), '21 MB');
    expect(formatSourceSize(23177123), '23 MB');
    expect(formatSourceSize(211188933), '211 MB');
    expect(formatSourceSize(1 << 40), '1.1 TB');
  });

  test('formatBytes preserves unit thresholds and formats gigabytes', () {
    expect(formatBytes(1023), '1023 B');
    expect(formatBytes(1024), '1.0 KB');
    expect(formatBytes(1024 * 1024), '1.0 MB');
    expect(formatBytes(1024 * 1024 * 1024), '1.00 GB');
    expect(formatBytes(5 * 1024 * 1024 * 1024 ~/ 4), '1.25 GB');
  });
}
