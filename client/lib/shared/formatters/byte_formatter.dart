/// Formats a byte count with binary unit thresholds for storage displays.
///
/// Unit labels retain the existing product vocabulary (KB/MB/GB), while each
/// threshold is a power of 1024.
String formatBytes(int sizeInBytes) {
  const kibibyte = 1024;
  const mebibyte = kibibyte * 1024;
  const gibibyte = mebibyte * 1024;

  if (sizeInBytes < kibibyte) return '$sizeInBytes B';
  if (sizeInBytes < mebibyte) {
    return '${(sizeInBytes / kibibyte).toStringAsFixed(1)} KB';
  }
  if (sizeInBytes < gibibyte) {
    return '${(sizeInBytes / mebibyte).toStringAsFixed(1)} MB';
  }
  return '${(sizeInBytes / gibibyte).toStringAsFixed(2)} GB';
}

/// Use decimal file sizes in Sources and release listings, as on Android.
String formatSourceSize(int bytes) {
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var amount = bytes.toDouble();
  var unit = 0;
  while (amount > 900 && unit < units.length - 1) {
    amount /= 1000;
    unit++;
  }
  final places = unit == 0 || amount >= 10 ? 0 : (amount < 1 ? 2 : 1);
  return '${amount.toStringAsFixed(places)} ${units[unit]}';
}
