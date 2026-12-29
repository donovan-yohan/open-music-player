# Import YouTube Music preferences

Use a [Google Takeout](https://takeout.google.com/) export to give SoundQ a starting point for recommendations. You can do this before playing a song in SoundQ. It works per account on a self-hosted server. You don’t need to connect your Google account to SoundQ.

## Get the export

1. In Takeout, choose **Deselect all**, then select **YouTube and YouTube Music**.
2. Under **All YouTube data included**, keep **history** and the music library (sometimes grouped with uploads). You don't need uploaded audio, videos, search history, playlists or other Google products.
3. Leave the music library as **CSV**. SoundQ reads the English **HTML** watch history from Takeout. For a new export, **JSON** under **Multiple formats** gives more precise times and avoids display language and time zone differences.
4. Request a one-time **ZIP** export. When Google makes it available, download it to a location you trust. Don’t send anyone the archive.

Google’s labels and files can vary. Its [export guide](https://support.google.com/accounts/answer/3024190?hl=en), [YouTube Music schema](https://developers.google.com/data-portability/schema-reference/youtube) and [activity schema](https://developers.google.com/data-portability/schema-reference/my_activity) describe the data, not a trained recommendation model. SoundQ builds its own preferences from the records it recognizes.

## Choose what to share

You only need to import once. For a large export, use the Mac and leave the ZIP there. On Android, open Discover on the same SoundQ server and account to use the saved preferences.

1. Sign in and open **Settings → YouTube Music → Choose export**.
2. On Mac, select the ZIP files from a single Takeout export together in Finder and click **Review**. Alternatively, choose the music library CSV, watch history (HTML or JSON), or both. On Android, choose a single ZIP, CSV, HTML or JSON file. Including the library helps SoundQ recognize saved songs in otherwise ambiguous history.
3. Uncheck songs to exclude them. You can filter by title or artist and select or deselect matches without changing the hidden selections. **Cancel** leaves your current import alone.
4. Check the count on **Save preferences** and confirm. Only the selected artist names, song titles and preference scores go to your SoundQ server. Choose **Open Discover** to see the results.

A saved song counts more than a single watch. A song you return to often can outrank a saved song, even if you never saved it. Recent activity adds a small boost. Scores stop at 100. The reader ignores ordinary videos unless their ID identifies a song in the supplied music library. It skips unclear activity rather than guessing from a video title. YouTube Music can include podcasts or videos, and channel names aren't always artists. Check the list before confirming.

The file, video IDs, watch times and search history stay out of the SoundQ request. The selected names and titles are private account data, visible to whoever administers the database and its backups. Importing does not save audio, add songs to your Library or playlists, count plays, or set likes and dislikes.

## Find and add songs

- **For you** suggests songs related to the import. SoundQ leaves out matching imported titles and recordings it can identify in your Library. A different edition or a song you heard elsewhere can still appear.
- **Release radar** shows recent recordings with a full first-release date in the last 90 days, newest first. **New releases** stays separate. On servers with a published catalog, it lists albums across the catalog, not just artists from your import.
- **+** on an eligible Discover song saves a permitted copy to your Library. **Sources** lets you check a recording without saving or downloading anything.
- In an empty private playlist, try **Recommended songs**. If there’s no catalog or it has no eligible suggestions, **From your Library** offers matching songs you already own. Tap **Add** for the one to start with. This works without MusicBrainz.
- With songs in the playlist, open **Similar songs** from its menu. **Add** uses a Library copy. **Save and add** both saves the permitted copy and adds it to that playlist. Dismiss catalog suggestions or refresh for another selection.
- **Song radio → Playlist** uses your preferences to reorder similar songs already in your Library. **Mix** looks for a transition from the last song. Choose **Add to playlist** on Mac or **+** on Android. Once the new song is confirmed at the end of your private playlist, it becomes the next starting point. Mix requires a tempo within 5% and favors similar energy and genre where available. Key has very little weight. Without usable tempo data or a close enough track, Mix can be empty. Switch to Playlist for broader matches.

## If the server has no catalog

Importing alone never sends your songs to a metadata provider. A published [SoundQ catalog](catalog.md) provides local suggestions and may have sources you can play or save. Catalog coverage and source permissions determine which actions appear. No match in a published catalog does not trigger an external search.

If the server has a [local MusicBrainz snapshot](metadata-index.md) instead, **For you** can suggest other songs by artists it recognizes. You’ll see the snapshot date. **Release radar** uses it only while it’s less than seven days old. You don’t need to enable online matching. Tap a local pick to open [its recording](recording-sources.md) without starting a provider search. For online picks and older servers, **Find sources** still starts a separate search by name.

Without a published catalog, you can still use Library radio. If your server offers **Match artists**, open it in **Settings → YouTube Music**. Review up to three song and artist pairs. Confirming lets your server search MusicBrainz for just those pairs. On visits to Discover it can then look up recordings by the matched artist IDs at most once per 24 hours. These are metadata suggestions only. If no artist matches exactly, try a different selection with clear single-artist credits. **Turn off matching** removes these links and stops future lookups without deleting your import.

## Update or remove your import

**Replace import** lets you review another file. It replaces the selection rather than combining exports. Repeating an identical selection with the same scores does not increase its influence. Changing the selection or scores turns off artist matching. **Remove import** deletes the preferences, artist links and associated recommendation snapshot. Your Library, playlists, listening history and feedback stay as they were. If a save loses its connection, use **Check status** before submitting again.

## File limits and troubleshooting

- Use UTF-8. The reader recognizes English export labels and `Watched …` records. A supported library CSV has `Video ID`, `Song Title`, `Album Title` and `Artist Name` or numbered columns starting with `Artist Name 1`.
- For history, use the original Takeout JSON array or English **My Activity History** HTML, not a page saved from a browser. SoundQ reads the activity text without opening links or running the page. It skips ads, incomplete records and unrecognized dates. If the format differs, try a JSON export.
- Use one account per import. SoundQ recognizes standard YouTube Takeout subfolders and the files `music library songs.csv`, `watch-history.json` and `watch-history.html` at a ZIP’s root. Choose only one history format. Multiple histories or libraries are rejected. If the names vary, extract just those documents locally and select them directly. Both apps offer the strongest 2,048 songs for review.
- **Mac:** Select up to 64 files, including regular ZIP and ZIP64 archives. Each ZIP must open independently, not as a fragment of a spanned or encrypted archive. SoundQ reads the directory (up to 64 MiB and 250,000 entries per ZIP) and skips unrelated file contents. Each music document can be up to 512 MiB. The reader handles up to 1,000,000 rows and 100,000 distinct songs across the selection. For very long histories, start with the library CSV alone.
- **Android:** A ZIP can contain up to 512 entries, 16 MiB compressed and 128 MiB expanded. A music document can be up to 96 MiB. The reader handles up to 100,000 rows and 25,000 distinct songs. For a larger export, import on Mac instead or make a smaller ZIP containing just the two files.
- If the file is unreadable or contains no clear music, nothing is saved. Try the original CSV or request the history in JSON. An empty recommendation list can also mean the catalog has no suitable matches or they are already in your Library.

## For hosts

Update the Go server and the clients you use (Mac or Android). Server startup applies the account table through the existing PostgreSQL migration path. No Google keys, separate importer service or background sync are needed. Allow up to 2 MiB of JSON on the authenticated profile route, use HTTPS, and keep request bodies out of logs. Treat database backups as private. To offer one-tap saves beyond the Library, publish catalog metadata and grant access only to copies you may serve and retain. See the [personal discovery API](../backend/docs/taste-api.md) and [radio ranking](../backend/docs/radio-api.md).
