import 'package:flutter_test/flutter_test.dart';

// The old Runner ignored this optional field. Check the extension before
// comparing the rest of the immutable capture.
void expectCapturedPrepareKey(String method, Map<String, Object?> args) {
  if (method != 'prepare') return;
  expectSync(
      args.remove('prepareRequestId'),
      matches(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'));
}
