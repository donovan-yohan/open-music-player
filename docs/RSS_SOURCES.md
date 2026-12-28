# Add podcasts to Discover

Update the backend and the client once. You can then change the shows on your server without rebuilding the app. New installations have no feeds.

## Configure a public RSS feed

Only use shows you can share with everyone who signs in to your server. Do not put private feeds, subscriber links, or credentials in this setting.

1. Set `SOUNDQ_SOURCES` in your backend environment. If you use Docker Compose, put the line in the Compose environment file. For example, to add *Castle Super Beast*, use:

   ```dotenv
   SOUNDQ_SOURCES='[{"type":"rss","id":"csb","url":"https://feeds.libsyn.com/46822/rss","aliases":["CSB","SBFC"]}]'
   ```

2. To add another show, append another object in the same JSON array. Give each show a distinct `id` and `url`. The name, artwork, and episodes come from the feed. `aliases` is optional.
3. Restart the server process with the new environment. For a running Compose stack, use `docker compose up -d --no-deps backend` with your usual project and file options. `docker compose restart` alone does not apply changed environment variables.
4. Open **Discover** in the updated app. Look for **Podcasts** and search for the show. If Discover was already open, leave the screen and return.

Use a public HTTPS RSS 2.0 URL. You can also use a show's website if its HTML head advertises one RSS feed. If the site lists several feeds, use the feed URL directly. SoundQ only contacts public HTTPS destinations on port 443, including redirects. It tries HTTPS for older HTTP links in RSS and never falls back to HTTP.

Use up to 12 sources. Each `id` starts with a lowercase letter or digit and can include hyphens and underscores. Keep it within 64 characters. Each show can have up to 16 aliases of 128 bytes each. Keep the ID and configured URL stable. Together they identify the show, even if the publisher renames it. SoundQ uses the episode GUID when present and otherwise uses the audio URL without common temporary signatures.

## Find an episode

Use the usual **Discover** field. On Android, select the **Podcasts** tab to see only episodes. Search checks the show name, aliases, episode title, episode number, and notes. A show name or alias at the start narrows the results to that show. For equally relevant matches, the newest episode comes first.

| Search | What it finds |
| --- | --- |
| `CSB403` or `CSB 403` | Episode 403 |
| `june` | The most recent June across all shows, including this month if it is June |
| `CSB june` | The same month for the show with the `CSB` alias |
| `Castle Super Beast june 2026` | June 2026 only |
| `CSB 2025` | Episodes published in 2025 |
| `last month` | The previous calendar month across all configured shows |

Put English month names or abbreviations at the end, optionally followed by a year. `CATALOG_TIMEZONE` controls the calendar and the displayed dates. It defaults to `UTC`. A month with no matches stays empty. Undated items appear only in searches without a date.

## Save an episode on Android

1. On Android 10 or later, allow file access if prompted. This is the same Android permission SoundQ uses for local audio.
2. Choose **Save to phone**. SoundQ downloads the episode into `Podcasts/SoundQ` on shared storage. The file and its local listening history belong to the device, not the signed-in account.
3. When the file is ready, choose **Play**. Saving never starts playback. You can also open the file from **Library** without a connection. The existing phone player remembers progress on recordings longer than ten minutes.

Episodes download before playback, regardless of size. SoundQ supports MP3, M4A, and Ogg audio up to 2 GiB per episode, subject to the phone's codec support. File sizes from the feed are estimates. The phone needs room for the complete file. If Android stops SoundQ during a transfer, reopen the app to clean up the unfinished file, then start the download again from Discover.

The transfer budget is 30 minutes. If a publisher sends no file length, the backend writes the episode to a temporary file before sending it to the client. Allow up to 2 GiB of temporary space per such download and configure any reverse proxy to allow a long wait for response headers.

## Desktop and web

In **Discover**, open an episode under **Podcasts** to see the notes. On macOS, Linux, and Windows, choose **Download episode** to save a file to Downloads. Keep the episode open until the download finishes. Closing it cancels the transfer. SoundQ does not import the file into your music library.

On the web, choose **Publisher page** when the feed includes a public episode link. The web app does not download or play episodes directly.

## Troubleshooting

- **No Podcasts section:** Check the client and server versions. An empty list or an older server hides the feature. Invalid configuration disables the entire list and logs `Configured sources disabled` without printing feed URLs. If you use a reverse proxy, make sure it forwards the `X-SoundQ-Sources: rss` response header on catalog searches and releases, including when the music catalog is not published.
- **Missing results:** The backend checks each feed at startup and every 30 minutes. On the first check and when a feed changes between healthy and unavailable, the backend logs its position in the list (starting at 1), not its URL. Look for `Podcast feed indexed` with the episode count or `Podcast feed refresh failed`. A failed refresh keeps the previous results in memory and retries after five minutes. Check that the publisher includes the episode and a supported audio enclosure. Feeds over 12 MiB or 4,096 items are not indexed.
- **Phone library full:** The Android library can index up to 20,000 audio files. SoundQ checks for room before saving another episode. If a file is already in `Podcasts/SoundQ` but does not appear in Library, choose **Update library** to scan again without downloading another copy.
- **Download fails:** Check storage, file access, and whether the publisher still offers the episode. A publisher may redirect to a login page. SoundQ does not sign in to publishers.
- **Remove a show:** Remove its entry and recreate the backend container. To disable all feeds, use `SOUNDQ_SOURCES=[]`. Saved phone files remain on the device.
