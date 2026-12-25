# Android system-media slice

The existing MediaLibraryService remains the only player/session/transport. Media3 is pinned at 1.11.1. Source contracts were fetched from Google's source JARs before implementation.

## Implemented

- Exported media service and Auto media descriptor. Connections require own UID or Media3 OS-trusted control plus verified package/UID identity. On API <33 legacy callbacks use PackageManager UID membership because Media3 does not set its verification flag there. There is no package-name allowlist, untrusted read access or blanket UID grant.
- Paged Media3 browsing: authenticated Library and Downloads folders; stable `library:<track>` / `device:<track>` IDs, bounded paging (1–100 rows, offset <=100000), search/results, subscription admission, metadata and artwork. Browse runs off-main via the existing API. A bounded 500-entry scope-owned admission cache prevents arbitrary controller IDs becoming audio grants. External URL/mediaUri requests are refused. Every playback item is resolved through the existing occurrence/grant path. Device items keep localOnly and omit remote artwork.
- Android Auto: see [Car browsing](#car-browsing).
- Voice request metadata resolves an authenticated search through onSetMediaItems. Held search/resumption is fenced by account and transport generation, including interruption cancellation. Browse/prepare never calls play. Media3 owns explicit play. Queue startup restores paused; metadata-only resumption never starts playback.
- AudioManager focus with pause-on-duck, transient resume token, explicit command cancellation, noisy and removed private-output pause. No telephony permission or second player. Calls are represented by OS audio focus loss. No automatic resume after noisy/route/permanent loss. Notification transport/metadata are Media3 defaults, with immutable session Activity intent and existing scoped artwork loader.
- Bounded reconnect attempts (1/2/4/8/16 seconds) rebuild a fresh connection without replaying old commands. Existing terminal connection guards remain. Queue metadata list is reused on progress-only projection ticks; queue visuals are remembered by list/current identity.
- Service-owned playback history producer. It matches the executed Flutter raw position >=30000ms OR natural completion rule, with track-ID dedup across same-track occurrences and reset on null/account retirement. Auto-transition completion uses the old canonical occurrence/track. POST `/me/plays` is off-main, remoteCurrent-only, exact201 and typed `{trackId,played:true}`. No context is invented where native queue lacks context provenance. Unlike Flutter, uncertain/failed writes are NOT blindly retried. There is no server idempotency key. Device-only and explicit localOnly playback do not post.

## Car browsing

Android Auto is a legacy `MediaBrowserCompat` client. Three of its habits differ from a Media3 `MediaBrowser`, and tests that use only the latter miss them:

- It binds before it is identified. Media3 calls `onGetSession` with an anonymous placeholder (negative UID, `LEGACY_CONTROLLER_PACKAGE_NAME`); returning null there means no car can ever connect. The placeholder is admitted, and `onConnect` still checks the real UID and OS trust before any root is returned.
- It asks for whole lists, which arrive as page 0 of `Int.MAX_VALUE` rows. These are answered with at most 200 rows (50 for search). Explicit pages keep the 1-100 bound and can go past the 200-song car Library.
- It loads list covers only from content URIs. `AutoArtworkProvider` serves JPEGs up to 320px under random names minted when a row is listed. It never exposes the signed source URL and stops serving when the account is retired. Playlist songs get theirs from `artworkUrl` in the playlist response, which older servers omit; Downloads never shows remote covers.

The tabs are Recent, Playlists (with Liked songs first), Library and Downloads. Without a server session only Downloads is offered. A tapped row's ID names its list, so the queue is that list positioned on the song; lists over 500 songs are windowed around it. The root waits up to 10 seconds for a session that is still being restored, and connected cars are told to reload when the account changes.

Back and Forward 15 seconds are session buttons that replace Like while `CarConnection` reports a car. The phone's media controls read the same platform list, and both screens have room for two extras: with Like as a third, the car moved Forward into its overflow menu. The manifest must keep its `<queries>` entry for that provider or Android 11+ reports no car. A skip uses the same admission as the progress bar and counts from any seek the output has not confirmed yet (`pendingSeekMs`), since the player still reports the old position.

`AndroidAutoBrowseTest` drives the real service with platform and support-library browsers. It does not run the Android Auto host. Phone audio outside Downloads is not listed, and a signed-out app shows an empty menu.

## Current-song Like

The service projects an account/track acknowledgement from the existing LibraryRepository. Media3 heart buttons use an opaque captured action in `customAction`, not extras (pinned Media3 ignores extras for command equality and legacy commands). Trusted admitted system controllers and own UID can invoke only that captured Like command; mix/Jam/Undo remain own-UID-only.

The repository shares one receipt/pending lock between Library rows and notification actions. No optimistic heart, playback command, selection epoch increment or queue replacement occurs. Next and same-ID replacement refuse a retained pre-admission offer; an entered write settles its original account/track independently. Query refinement preserves its own filter and metadata while accepting shared heart readback. Unknown/off-page current tracks are read through the existing owned Library page contract without changing that filter. Device-only, localOnly, mixed, retired and locked items cannot write. Disk-restored metadata is not liked acknowledgement.

Uncertain writes send once and keep a distinct outcome. The offered “Reload Like status” action performs GET-only reconciliation; only a fresh acknowledged action can toggle afterward. Readback failure is distinct from refusal and uncertainty. `NotificationLikeJourneyTest` compiles the actual MediaSession/controller Like/Unlike path. Host callback extraction executes actual service bodies, LibraryRepository, SoundQApi and trusted synthetic TLS, not OS notification paint or tap behavior.

## Bounded instrumentation

MainActivity exposes debug/test opt-in start/end, records actual Window FrameMetrics plus native touch dispatch. Maximum 600 frame and 600 input samples, maximum60s, stops when Activity stops. No per-frame disk writes. Output is private `filesDir/interaction-queue.json` in the supplied populated ordinary-root journey.

Frame columns: totalNs, inputHandlingNs, layoutMeasureNs, drawNs, deadlineNs, droppedCallbacks. Android FrameMetrics values are nanoseconds. Deadline is -1 before API31. droppedCallbacks is a count, not frame time. Input columns: dispatchNs and eventAgeNs. Event age converts uptime milliseconds to nanoseconds; dispatch uses elapsedRealtimeNanos. Neither is input-to-photon latency, FPS, acoustic timing or audio CPU. Overflow counts remain in the report. This is diagnostic instrumentation, not a calibrated performance gate.

`InteractionPerformanceJourneyTest` compiles a 120-occurrence actual service queue, routed native queue scroll and audio controls. It is not executed in this lane. Waveform/nativeMix files remain independent. Later integration can call the same Activity collector for the real waveform flow; no moving waveform interface is assumed. W6 design ZIP/reference is design evidence only, not Android smoothness.

## Remaining qualification

Parent owns actual OS/Auto/Assistant host, foreground focus permission behavior on Android15+, lockscreen/media buttons, phone calls, Bluetooth/USB disconnects, service process death/reconnect and reboot resumption, notification artwork/actions, real queue gesture acceptance, and quiet matched performance/audio/physical measurements. No emulator/ADB/install occurred. Reboot MediaButtonReceiver is not added. Current-song Like is source/host qualified; OS notification paint/tap remains unaccepted. No background UI frame-clock/waveform rewrite is claimed. Historical playlist position failure and its assertions remain untouched.
