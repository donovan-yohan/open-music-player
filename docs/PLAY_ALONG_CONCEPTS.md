# Play Along screen concepts

Start with the ordinary Now playing source. Opening, closing, and switching views never starts audio or changes queue state. This is for listening, singing and playing along by ear. There is no microphone, instrument input or scoring.

## Mobile full screen

- **Open:** one named Play Along action in the full player's secondary actions. Keep the current Now playing screen and its Song/Queue choice intact on return. Play Along itself is source-time only.
- **Top:** back, compact square artwork, song title and artist. Keep artwork as an identifier rather than a background that competes with the words.
- **Center:** large, left-aligned lyrics. Anchor the active phrase slightly above the center, with enough next text visible to take a breath. Fill a timed syllable in place; don't move or resize its glyphs. For line-only data, change the whole-line emphasis at the cue, with no fake sweep. Wrap Japanese naturally and preserve the provider's segmentation. Keep line contrast readable in both themes and don't make color alone carry the active state.
- **Above the transport:** a stable `Now → Next` chord strip, leaving primary space to the words. Keep chord names compact and monospaced; a tap can disclose suggested Guitar/Piano voicings without covering transport. Leave a genuine gap empty rather than holding the last chord. During a pitch change, hide unqualified chords instead of continuing to show source-key fingering. Pitch-preserving speed changes don't affect note names.
- **Bottom:** reuse the song scrubber and previous/play/pause/next. Permit manual lyric scrolling without fighting it. A `Follow playback` button appears after the user scrolls away. Activating a lyric line seeks through the current player; a scroll gesture never seeks.

## Desktop right panel

- Toggle Play Along from the persistent player, not a new navigation destination. Place a docked right panel beside Library, playlist, or Queue so browsing context stays visible; keep the bottom player and its focus behavior. Collapse the panel at narrow widths instead of squeezing the main route and lyrics into unreadable strips.
- Keep a compact song header and a sticky current/next chord row. Lyrics get their own scroll region; on wider allocations, the optional chord shape can sit below the sticky row without reducing lyric width. Tab moves normally through panel, shell and transport; Escape can close the panel and restore focus to its toggle. Don't take global Space or skip keys away from the player.
- Use the same cue states as mobile. Lyrics can work with chords still preparing; a chords-only song can use the spare area for the progression. If timed lyrics aren't available, say so once in the lane and keep the rest usable. A temporary lookup failure gets its own Retry, not a demand to restart playback.

## Playback behavior to prove

1. Render both lanes from the accepted occurrence's source position. Use the same advancing sample for the lyric sweep and chord boundaries; don't add another transport or wall-clock countdown. Freeze in pause and buffering; re-anchor on seek, rate change or discontinuity. Never change the cue timestamps for a BPM change. Reduced motion snaps the active line into view rather than easing the whole list.
2. During a scrub the lyrics and chords preview the requested source position together. Release emits one seek; the result reconciles to the player's accepted position. Cancel returns both lanes to the live position. A cue click is subject to the same source and seek acknowledgement checks. Seeking or changing rate must not refetch lyrics or restart chord analysis.
3. A delayed cue result must match the active account, occurrence incarnation and admitted playback `sourceRevision`. On skip, repeat or cut replacement, unaffiliated cues must not flash. Start with qualified single-source playback; do not guess which voice represents a multi-source overlap.
4. Qualify straight playback, a reverse scrub into a phrase, resume after a pause and a pitch-preserving tempo ramp. Compare early, middle and late vocal/chord landmarks against the **actual audible source**. Use a rights-cleared synthetic fixture for control behavior, then the authorized exact cut of Sakanaction’s “新宝島” for quality. Include live/instrumental or ambiguous-provider controls. Backend timing and browser fixture motion are not device acceptance.

Android implementation: the ordinary `ProductApp.kt` Player branch mounts `PlayerPlayAlong.kt` in the full player and passes the existing `FullPlayerClock.kt` preview and seek actions to both lanes. The local implementation highlights timed spans and has no new BPM editor or chord-diagram control. The Flutter desktop companion panel remains a design proposal: `desktop_listening_shell.dart` owns the route/mini-player geometry, not playback; give it a panel slot fed by the playback projection above the shell.
