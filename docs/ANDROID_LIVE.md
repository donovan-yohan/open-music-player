# Android live check

`scripts/android-live` runs the real Android app on an emulator against a
throwaway backend. Use it to see a change working, or to record it. Searches and
previews reach the real YouTube and SoundCloud, which fixture tests cannot show.

## Run it

```bash
scripts/android-live up      # backend, private HTTPS and a test account
scripts/android-live app     # emulator, build, install and sign in
scripts/android-live do --record search \
  tap:Discover "tap:Music search query" "type:natsuiro yuzu" see:SoundCloud wait:3
scripts/android-live down    # remove everything except the captures
```

After a backend change, run `up` again. After an app change, run `app` again. It
clears the app's data and signs in each time.

`--source DIR` runs another checkout. Each checkout has its own backend, data,
routes and emulator, so several can run at once.

## Steps

| Step | Does |
|---|---|
| `tap:LABEL` | Waits up to 40 seconds for the label, then taps it |
| `type:TEXT` | Types into the focused field. Plain ASCII only |
| `see:LABEL`, `gone:LABEL` | Waits for the label to appear or go away |
| `wait:SECONDS` | Waits |
| `key:BACK` | Presses an Android key |
| `swipe:up`, `swipe:down` | Scrolls |
| `shot:NAME` | Saves a screenshot |

A label is visible text or a content description. A failed step saves a
screenshot and prints its path.

`--record NAME` saves a video and a sheet of frames. For a short animation, take
a closer look at part of the video:

```bash
scripts/android-live sheet VIDEO --from 4 --seconds 1 --fps 30
```

On a busy computer the emulator draws only a few frames a second and can miss a
short animation completely. `do --slow 12` plays animations 12 times slower.

## Requirements

- Docker, Tailscale with HTTPS certificates, and ffmpeg.
- An Android SDK with `system-images;android-34;google_apis` for this machine and
  the command-line tools. The JDK comes from `JAVA_HOME` or Android Studio.

The app accepts only HTTPS, so the backend is published to your tailnet on an
unused port from 18700. It is never public.

## What it will not do

- It drives only an emulator it created. A phone is refused.
- It does not read the checkout's `.env`, so no real keys or accounts are used.
- It does not replace or remove another Tailscale route.
- It does not start the analyzer, which needs several GB. Waveforms, keys and
  tempo stay empty.

It is not evidence for audio quality, real headphones or a signed install. Use
`scripts/dogfood-android` for a physical phone.
