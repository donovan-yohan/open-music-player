# Synthetic Queue DJ cache fixtures

These are generated tones, not recordings or account media. The MP3 encode uses
`-vn -c:a libmp3lame -q:a 5`, matching the backend's standard MP3 normalization
options. A and B have 96,000 gapless frames at 48 kHz stereo, with the strong
channel reversed. `fractional` has 96,001 frames; a floor-to-milliseconds check
would incorrectly admit it to the same 2,000 ms placement. `2250` has 108,000
frames; it isolates catalog timing lost by the ordinary playlist payload,
without requiring any change to the decoder gate.

With FFmpeg 9.0.2 (default Xing/gapless tag enabled):

```sh
ffmpeg -f lavfi -i 'aevalsrc=0.22*sin(2*PI*431*t)|0.04*sin(2*PI*670*t):s=48000:d=2' -vn -c:a libmp3lame -q:a 5 queue-cache-a.mp3
ffmpeg -f lavfi -i 'aevalsrc=0.04*sin(2*PI*331*t)|0.22*sin(2*PI*570*t):s=48000:d=2' -vn -c:a libmp3lame -q:a 5 queue-cache-b.mp3
ffmpeg -f lavfi -i 'aevalsrc=0.22*sin(2*PI*431*t)|0.04*sin(2*PI*670*t):s=48000' -af atrim=end_sample=96001 -vn -c:a libmp3lame -q:a 5 queue-cache-fractional.mp3
ffmpeg -f lavfi -i 'aevalsrc=0.22*sin(2*PI*431*t)|0.04*sin(2*PI*670*t):s=48000:d=2.25' -vn -c:a libmp3lame -q:a 5 queue-cache-2250.mp3
```

SHA-256:

```text
9233ec64f6b5787a0dd896e4955383d8949ea2ff1836a1048df7d636bfd6e2ea  queue-cache-a.mp3
cbf286bcec979766d632485dc3b36a9afa779ec9225959a7ab270b5b6b33f43d  queue-cache-b.mp3
6b7a48b2ec8757d8572adf700d72b8de73747783a5bea9c8260e129396b31fe2  queue-cache-fractional.mp3
8f05b2de582e7fa3e70b75759eac1e957d38ec06593619fd75d0bf7d0531c567  queue-cache-2250.mp3
```

On macOS, the mounted regression invokes the production Swift decoder through a
standalone source fixture (Xcode Command Line Tools required). Only the native
transport IPC replies, ordinary voice clock, auth/storage and object transfer
are fixtures; no app launch or audio device is needed. From `client/`:

```sh
flutter test --no-pub test/signed_queue_core_test.dart --plain-name 'prewarmed imported MP3 playlist'
flutter test --no-pub test/signed_queue_core_test.dart --plain-name 'cold imported MP3 playlist'
```
