# Import listening preferences from YouTube Music and Spotify

You can get recommendations before your first SoundQ play. Sign in on Mac or Android, open **Settings → Listening imports** and choose a service. Save each import once. Open Discover on the same SoundQ account on either device to use both.

The apps read the files locally. You review the songs before your server gets the selected artists, titles and scores. The raw exports stay on your device. You don't need to connect either provider. SoundQ uses these scores to rank songs. It doesn't copy a provider's model, train a new one or turn the records into SoundQ plays.

## Get a Spotify export

Request a download in [Spotify's privacy settings](https://www.spotify.com/account/privacy/). [Spotify describes the data in each package](https://support.spotify.com/us/article/understanding-your-data/).

- **Account data** includes your saved tracks and recent streaming history. Use `YourLibrary.json` and the music history files, for example `StreamingHistory_music_0.json` or `StreamingHistory0.json`.
- **Extended streaming history** covers a longer period. Use all the audio history parts, for example `Streaming_History_Audio_2023-2024_0.json` or `endsong_0.json`. Include `YourLibrary.json` from Account data if you want saved songs too.

Choose **Import Spotify**. Select both ZIPs together, or select the JSON files you want in one pass. Include at most one saved tracks file. Keep different Spotify accounts separate. To update an existing Spotify selection, include all the parts you still want, not just the latest one.

SoundQ uses the extended music history instead of the standard history when both are present. A play needs a clear artist and title, a valid time and at least 30 seconds of listening. SoundQ skips podcasts, audiobooks, explicit skips and private sessions where the export marks them. Standard history doesn't identify private sessions or skips. Use extended history if those distinctions matter. A saved track can still qualify on its own.

The same play in two files counts once. A saved song starts at 60 points. An unsaved song starts at 20 after its first qualifying play. Each qualifying play adds 4, including the first. Listening in the last 90 days adds another 4 once. The maximum is 100.

## Get a YouTube Music export

1. In [Google Takeout](https://takeout.google.com/), choose **Deselect all**, then select **YouTube and YouTube Music**.
2. Under **All YouTube data included**, keep **history** and the music library (sometimes grouped with uploads). You don't need uploaded audio, videos, search history, playlists or other Google products.
3. Leave the music library as **CSV**. SoundQ reads the English **HTML** watch history from Takeout. For a new export, **JSON** under **Multiple formats** gives more precise times and avoids display language and time zone differences.
4. Request a one-time **ZIP** export. When Google makes it available, download it to a location you trust. Don’t send anyone the archive.

Google’s labels and files can vary. Its [export guide](https://support.google.com/accounts/answer/3024190?hl=en), [YouTube Music schema](https://developers.google.com/data-portability/schema-reference/youtube) and [activity schema](https://developers.google.com/data-portability/schema-reference/my_activity) describe the data, not a trained recommendation model. SoundQ builds its own preferences from the records it recognizes.

Choose **Import YouTube Music**. On Mac, select the ZIP files from a single Takeout export together in Finder and click **Review**. Alternatively, choose the music library CSV, watch history (HTML or JSON), or both. On Android, choose a single ZIP, CSV, HTML or JSON file. Including the library helps SoundQ recognize saved songs in otherwise ambiguous history.

A saved song counts more than a single watch. A song you return to often can outrank a saved song, even if you never saved it. Recent activity adds a small boost. Scores stop at 100. The reader ignores ordinary videos unless their ID identifies a song in the supplied music library. It skips unclear activity rather than guessing from a video title. YouTube Music can include podcasts or videos, and channel names aren't always artists. Check the list before confirming.

## Review either import

Both apps show the strongest 2,048 songs per service.

1. Uncheck songs to exclude them. You can filter by title or artist and select or deselect matches without changing the hidden selections. **Cancel** leaves your current import alone.
2. Check the count on **Save preferences** and confirm. Only the selected artist names, song titles and preference scores go to your SoundQ server. Choose **Open Discover** to see the results.

The files, provider IDs, play times and search history stay out of the SoundQ request. The selected names and titles are private account data, visible to whoever administers the database and its backups. Importing does not save audio, add songs to your Library or playlists, count plays, or set likes and dislikes.

## Find and add songs

- **For you** suggests songs related to the import. SoundQ leaves out matching imported titles and recordings it can identify in your Library. A different edition or a song you heard elsewhere can still appear.
- **Release radar** shows recent recordings with a full first-release date in the last 90 days, newest first. **New releases** stays separate. On servers with a published catalog, it lists albums across the catalog, not just artists from your import.
- **+** on an eligible Discover song saves a permitted copy to your Library. **Sources** lets you check a recording without saving or downloading anything.
- In an empty private playlist, try **Recommended songs**. If there’s no catalog or it has no eligible suggestions, **From your Library** offers matching songs you already own. Tap **Add** for the one to start with. This works without MusicBrainz.
- With songs in the playlist, open **Similar songs** from its menu. **Add** uses a Library copy. **Save and add** both saves the permitted copy and adds it to that playlist. Dismiss catalog suggestions or refresh for another selection.
- **Song radio → Playlist** uses your preferences to reorder similar songs already in your Library. On Android, **Queue → Radio after queue** uses the same ranking once your own picks and the list you started finish. To see suggestions without turning on autoplay, open **Queue actions → Browse similar songs**.
- **Mix** looks for a transition from the last song, without using your listening imports. Choose **Add to playlist** on Mac or **+** on Android. Once the new song is confirmed at the end of your private playlist, it becomes the next starting point. Mix requires a tempo within 5% and favors similar energy and genre where available. Key has very little weight. Without usable tempo data or a close enough track, Mix can be empty. Switch to Playlist for broader matches.

## If the server has no catalog

Importing alone never sends your songs to a metadata provider. A published [SoundQ catalog](catalog.md) provides local suggestions and may have sources you can play or save. Catalog coverage and source permissions determine which actions appear. No match in a published catalog does not trigger an external search.

If the server has a [local MusicBrainz snapshot](metadata-index.md) instead, **For you** can suggest other songs by artists it recognizes. You’ll see the snapshot date. **Release radar** uses it only while it’s less than seven days old. You don’t need to enable online matching. Tap a local pick to open [its recording](recording-sources.md) without starting a provider search. For online picks and older servers, **Find sources** still starts a separate search by name.

Without a published catalog, you can still use Library radio. In **Settings → Listening imports**, choose **Review artist matching** on Mac or **Match artists** on Android if your server offers it. Review up to three song and artist pairs. Confirming lets your server search MusicBrainz for just those pairs. On visits to Discover it can then look up recordings by the matched artist IDs at most once per 24 hours. These are metadata suggestions only. If no artist matches exactly, try a different selection with clear single-artist credits. **Turn off matching** removes these links and stops future lookups without deleting your import.

## Update or remove your import

Each service has its own **Replace** and **Remove** actions. Replacing Spotify leaves YouTube Music intact and vice versa. A matching artist and title count once at the stronger score, even if both lists are full. Removing one import restores the other score for shared songs. Repeating an identical selection does not increase its influence.

Changing either selection turns off online artist matching and clears the associated recommendation snapshot. Removing the last import clears the imported preferences. Your Library, playlists, listening history and feedback stay as they were. If a save loses its connection, use **Check status** before submitting again. If another device changed the profile, review the latest version before making a new change.

## File limits and troubleshooting

### Spotify

- Use up to 64 UTF-8 JSON or ZIP files in one selection. In a ZIP, keep the original filenames at the root or directly inside `Spotify Account Data`, `Spotify Extended Streaming History` or `MyData`. If a ZIP has a different layout, extract the music files locally and select them together.
- **Mac:** Up to 256 music documents, 512 MiB of uncompressed music data, 1,000,000 rows and 100,000 distinct songs.
- **Android:** Up to 192 MiB of input and 192 MiB expanded in total, 512 ZIP entries, 250,000 rows and 25,000 distinct songs. Each ZIP still has the Android archive limits below. For a larger archive, select loose JSON files or use Mac.
- If no song qualifies, you can't save the selection. Check that you're using music history or saved tracks rather than a playlist, podcast or video file. Canceling or opening an unreadable export leaves both imports alone.

### YouTube Music

- Use UTF-8. The reader recognizes English export labels and `Watched …` records. A supported library CSV has `Video ID`, `Song Title`, `Album Title` and `Artist Name` or numbered columns starting with `Artist Name 1`.
- For history, use the original Takeout JSON array or English **My Activity History** HTML, not a page saved from a browser. SoundQ reads the activity text without opening links or running the page. It skips ads, incomplete records and unrecognized dates. If the format differs, try a JSON export.
- Use one account per import. SoundQ recognizes standard YouTube Takeout subfolders and the files `music library songs.csv`, `watch-history.json` and `watch-history.html` at a ZIP’s root. Choose only one history format. Multiple histories or libraries are rejected. If the names vary, extract just those documents locally and select them directly.
- **Mac:** Select up to 64 files, including regular ZIP and ZIP64 archives. Each ZIP must open independently, not as a fragment of a spanned or encrypted archive. SoundQ reads the directory (up to 64 MiB and 250,000 entries per ZIP) and skips unrelated file contents. Each music document can be up to 512 MiB. The reader handles up to 1,000,000 rows and 100,000 distinct songs across the selection. For very long histories, start with the library CSV alone.
- **Android:** A ZIP can contain up to 512 entries, 16 MiB compressed and 128 MiB expanded. A music document can be up to 96 MiB. The reader handles up to 100,000 rows and 25,000 distinct songs. For a larger export, import on Mac instead or make a smaller ZIP containing just the two files.
- If the file is unreadable or contains no clear music, nothing is saved. Try the original CSV or request the history in JSON. An empty recommendation list can also mean the catalog has no suitable matches or they are already in your Library.

## For hosts

Go server startup applies the account table through the existing PostgreSQL migration path. Existing YouTube Music preferences stay in place. Update the server first, then the clients. Older apps cannot edit imports while Spotify is present. No Google or Spotify keys, separate importer service or background sync are needed. Allow up to 2 MiB of JSON on the authenticated profile route, use HTTPS, and keep request bodies out of logs. Treat database backups as private. To offer one-tap saves beyond the Library, publish catalog metadata and grant access only to copies you may serve and retain. See the [personal discovery API](../backend/docs/taste-api.md) and [radio ranking](../backend/docs/radio-api.md).
