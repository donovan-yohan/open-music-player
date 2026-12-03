# Synthetic Queue DJ cache fixtures

These are generated tones, not recordings or account media. The MP3 encode uses
`-vn -c:a libmp3lame -q:a 5`, matching the backend's standard MP3 normalization
options. A and B have 96,000 gapless frames at 48 kHz stereo, with the strong
channel reversed. `fractional` has 96,001 frames; its full-source extent still
projects to 2,000 ms, but the WAV and native decks must retain all 96,001 frames.
Without the plain-Queue full-source policy, the Swift probe still refuses the
adjacent 1,999 and 2,001 ms nominal durations. `2250` has 108,000 frames and
isolates catalog timing lost by the ordinary playlist payload. `3500` and `500`
have 168,001 and 24,001 frames respectively. They exercise a 1,500 ms catalog
mismatch in either direction, with all decoded frames retained on the decks.

With FFmpeg 9.0.2 (default Xing/gapless tag enabled):

```sh
ffmpeg -f lavfi -i 'aevalsrc=0.22*sin(2*PI*431*t)|0.04*sin(2*PI*670*t):s=48000:d=2' -vn -c:a libmp3lame -q:a 5 queue-cache-a.mp3
ffmpeg -f lavfi -i 'aevalsrc=0.04*sin(2*PI*331*t)|0.22*sin(2*PI*570*t):s=48000:d=2' -vn -c:a libmp3lame -q:a 5 queue-cache-b.mp3
ffmpeg -f lavfi -i 'aevalsrc=0.22*sin(2*PI*431*t)|0.04*sin(2*PI*670*t):s=48000' -af atrim=end_sample=96001 -vn -c:a libmp3lame -q:a 5 queue-cache-fractional.mp3
ffmpeg -f lavfi -i 'aevalsrc=0.22*sin(2*PI*431*t)|0.04*sin(2*PI*670*t):s=48000:d=2.25' -vn -c:a libmp3lame -q:a 5 queue-cache-2250.mp3
ffmpeg -f lavfi -i 'aevalsrc=0.22*sin(2*PI*431*t)|0.04*sin(2*PI*670*t):s=48000' -af atrim=end_sample=168001 -vn -c:a libmp3lame -q:a 5 queue-cache-3500.mp3
ffmpeg -f lavfi -i 'aevalsrc=0.04*sin(2*PI*670*t)|0.22*sin(2*PI*431*t):s=48000' -af atrim=end_sample=24001 -vn -c:a libmp3lame -q:a 5 queue-cache-500.mp3
```

SHA-256:

```text
9233ec64f6b5787a0dd896e4955383d8949ea2ff1836a1048df7d636bfd6e2ea  queue-cache-a.mp3
cbf286bcec979766d632485dc3b36a9afa779ec9225959a7ab270b5b6b33f43d  queue-cache-b.mp3
6b7a48b2ec8757d8572adf700d72b8de73747783a5bea9c8260e129396b31fe2  queue-cache-fractional.mp3
8f05b2de582e7fa3e70b75759eac1e957d38ec06593619fd75d0bf7d0531c567  queue-cache-2250.mp3
3b090da5575684934d0f6bd7a5e2a45ac299008e9c21a3effde873da27948bf2  queue-cache-3500.mp3
69a1d6d43447f1aaeef364ae1a0ef36bfc1cbff5541ce74f157274a0f9e5337e  queue-cache-500.mp3
```

On macOS, the mounted regression invokes the production Swift decoder through a
standalone source fixture (Xcode Command Line Tools required). Only the native
transport IPC replies, ordinary voice clock, auth/storage and object transfer
are fixtures; no app launch or audio device is needed. From `client/`:

```sh
flutter test --no-pub test/signed_queue_core_test.dart --plain-name 'cached Queue DJ'
flutter test --no-pub test/signed_queue_core_test.dart --plain-name 'cold imported MP3 playlist'
```
