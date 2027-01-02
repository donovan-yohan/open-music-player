package com.soundq.android

import android.app.Application
import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import com.soundq.android.data.*
import com.soundq.android.data.originalimport.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.combine
import okhttp3.OkHttpClient
import java.io.File
import java.security.KeyStore
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey

open class SoundQApplication : Application() {
    lateinit var graph: AppGraph
        internal set
    override fun onCreate() {
        super.onCreate()
        graph = createGraph()
        graph.start()
    }
    internal open val carConnection:kotlinx.coroutines.flow.Flow<Boolean> get()=com.soundq.android.playback.system.CarConnection.observe(this)
    /** The service owns one callback backend. Legacy output fixtures use the factory below. */
    internal open fun createCallbackLibraryPlayer(
        grants: java.util.concurrent.ConcurrentHashMap<String, com.soundq.android.playback.MediaGrant>,
        jobs: CoroutineScope,
    ): androidx.media3.common.Player = com.soundq.android.playback.nativeengine.NativeCallbackPlayer(graph, grants, jobs)

    /** Construction-only legacy fixture seam. Never selected by the production service. */
    internal open fun createLibraryPlayer(
        output: androidx.media3.exoplayer.ExoPlayer,
        grants: java.util.concurrent.ConcurrentHashMap<String, com.soundq.android.playback.MediaGrant>,
        jobs: CoroutineScope,
    ): androidx.media3.common.Player = com.soundq.android.playback.ServiceQueuePlayer(output)

    protected open fun createGraph(): AppGraph = AppGraph(this, ApiEndpoint.parse(BuildConfig.OMP_API_BASE_URL))
}
/** Application composition, not a visual/global playback coordinator. */
class AppGraph internal constructor(context: Context, val endpoint: ApiEndpoint, apiClient: OkHttpClient = OkHttpClient(), store: SessionStore? = null, val mediaClient: OkHttpClient = OkHttpClient.Builder().followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false).build(), radarFixtureAdmission:Boolean=false, originalImportFixtureMode:String?=null,
    // Construction-only substitution of the existing repository dependency for fault fixtures.
    openPhoneAudioStore: (File) -> com.soundq.android.data.deviceaudio.DeviceListeningStore = { com.soundq.android.data.deviceaudio.DeviceListeningStore(it) },
) : AutoCloseable {
    // Construction-only test substitution uses isolated TLS; production shares Radar's pool.
    internal var enrichmentArtworkPool = com.soundq.android.product.discovery.radarArtworkPool
    init {require(!radarFixtureAdmission||endpoint.base.host in setOf("localhost","fixture.invalid"))}
    init {require(originalImportFixtureMode==null || originalImportFixtureMode in setOf("fixture","fixture-readback") && endpoint.base.host=="127.0.0.1")}
    internal val applicationContext: Context = context.applicationContext
    val directory=File(context.noBackupFilesDir.canonicalFile,"soundq").apply {mkdirs()}
    internal val contextStarts=com.soundq.android.playback.ContextStartAdmission(File(directory,"context-starts"))
    internal var catalogListening: com.soundq.android.playback.CatalogListening? = null
    internal val catalogNow = kotlinx.coroutines.flow.MutableStateFlow<com.soundq.android.playback.CatalogNow?>(null)
    val queueSettings=QueueSettingsRepository(FileQueuePreferencesStore(File(directory,"queue-settings.v1.json")))
    val session=AccountSession(endpoint,store ?: EncryptedSessionStore(File(directory,"session.v1"),::keystoreKey))
    val appearancePreferences=com.soundq.android.data.preferences.AppearancePreferences(File(directory,"appearance.v1.json"))
    val djModePreferences=com.soundq.android.data.preferences.DjModePreferences(File(directory,"dj-mode.v1.json"))
    val keyNotationPreferences=com.soundq.android.data.preferences.KeyNotationPreferences(File(directory,"key-notation.v1.json"))
    val storagePreferences=com.soundq.android.data.preferences.StoragePreferences(File(directory,"storage-preferences.v1.json"))
    val swipeQueuePreferences=com.soundq.android.data.preferences.SwipeQueuePreferences(File(directory,"swipe-queue.v1.json"))
    val listeningPreferences=com.soundq.android.data.preferences.EndOfQueuePreferences(File(directory,"end-of-queue.v1.json"))
    val crossfadePreferences=com.soundq.android.data.preferences.CrossfadePreferences(File(directory,"crossfade.v1.json"))
    val localUnlock=com.soundq.android.localunlock.LocalUnlock(File(directory,"local-unlock.v1.json"),session)
    val temporaryAudio by lazy {com.soundq.android.data.cache.TemporaryAudioCache(File(directory,"temporary-audio"),session)}
    val api:SoundQApi=SoundQApi(session,apiClient,com.soundq.android.data.acquisition.IntakeReceipts(File(directory,"intake-receipts.v1.json")),
        libraryOwnershipReadback={scope->discovery.libraryChanged(scope);musicAdds.recheck(scope)},originalImports={originalImports})
    val timeline=com.soundq.android.data.timeline.TimelineRepository(session,File(directory,"timeline"),api::analysisWaveform)
    val arrangementSave=com.soundq.android.data.timeline.ArrangementSave(api,timeline)
    val library=LibraryRepository(session,api::library,api::like,LibrarySortStore(File(directory,"library-sort")))
    internal val libraryArtwork=com.soundq.android.product.artwork.LibraryArtwork(session,mediaClient)
    private val autoArtworkLoader=com.soundq.android.playback.ScopedArtworkLoader(this)
    internal val autoArtwork=com.soundq.android.playback.system.AutoArtwork(session,applicationContext.packageName+".artwork",autoArtworkLoader::load)
    val trackDetails=com.soundq.android.data.trackdetails.TrackDetailsRepository(api,library)
    val downloads=com.soundq.android.data.offline.DeviceDownloads(File(directory,"device-downloads"),session,api,mediaClient)
    val playlists=com.soundq.android.data.playlists.PlaylistRepository(api)
    internal val radios = com.soundq.android.data.ContextRadios(api)
    val playlistDetail=com.soundq.android.data.playlists.PlaylistDetailRepository(api).apply {
        onAccepted = { scope, id, detail, newVisit -> radios.accept(scope, id.value, detail, newVisit) }
    }
    val playlistSync=com.soundq.android.data.playlists.PlaylistSourceSyncRepository(api,playlistDetail,com.soundq.android.data.acquisition.IntakeReceipts(File(directory,"playlist-sync-receipts.v1.json")),playlists=playlists)
    val playlistBlend=com.soundq.android.data.playlists.PlaylistBlendRepository(api,playlistDetail,downloads)
    val playlistOrder=com.soundq.android.data.playlists.PlaylistOrderRepository(api,playlistDetail)
    val queuePlaylist=com.soundq.android.data.playlists.QueuePlaylistRepository(api)
    val playlistManagement=com.soundq.android.data.playlists.PlaylistManagementRepository(api,playlistDetail)
    val harmonic=com.soundq.android.data.harmonic.HarmonicRepository(api,playlistDetail,djModePreferences)
    val playlistMembership=com.soundq.android.data.playlists.PlaylistMembershipRepository(api,library)
    val home=com.soundq.android.data.home.HomeFeedRepository(session,api)
    val acquisition=com.soundq.android.data.acquisition.AcquisitionRepository(session,api)
    val incomingShares=com.soundq.android.data.acquisition.IncomingShares(File(directory,"incoming-share.v1"))
    val imports=com.soundq.android.data.imports.ImportRepository(session,api,library)
    val catalog=com.soundq.android.data.catalog.CatalogRepository(api,com.soundq.android.data.catalog.CatalogMembershipJournal(File(directory,"catalog-membership.v1.json")))
    // The same account-bound owner negotiates legacy search and personal releases on older servers.
    val discovery=com.soundq.android.data.discovery.DiscoveryRepository(session,api,historyDirectory=File(directory,"discover-history"),radarAdmitted=true,unifiedSearch=true,indexedSearch=true,musicSearch=true)
    val io=CoroutineScope(SupervisorJob()+Dispatchers.IO)
    internal fun refreshCatalogLibrary(scope: AccountScope) = library.scheduleImportRefresh(scope, io, api::libraryImportRefresh)
    internal val catalogEdits = com.soundq.android.data.discovery.CatalogEdits(api, io, ::refreshCatalogLibrary) { scope, copy ->
        catalogNow.value?.takeIf { it.scope.epoch == scope.epoch && it.song.copy == copy }?.let { catalogListening?.rejected(it) }
    }
    internal val musicAdds = com.soundq.android.data.discovery.MusicAdds(api, io, imports::follow, imports::unfollow) { scope, track, old ->
        track?.let { rememberCatalogTrack(scope, it) }
        refreshCatalogLibrary(scope)
        old?.let(playlistDetail::replaced)
    }
    init { io.launch { session.scopeRevision.collect { catalogEdits.retireObsolete(); musicAdds.retireObsolete() } } }
    init { io.launch { musicAdds.observe(imports.jobs) } }
    init { imports.songs = musicAdds::take; imports.progressObservation.arrived = { scope -> io.launch { musicAdds.resume(scope) } } }
    internal val phoneAudio=com.soundq.android.data.device.PhoneAudioRepository(this, openPhoneAudioStore)
    internal val podcasts=com.soundq.android.data.podcast.PodcastDownloads(this)
    private val phoneImportOriginals=PhoneImportOriginals(phoneAudio,session::version)
    internal val originalImports=OriginalImportRepository(session,OriginalImportJournal(File(directory,"original-import.v1.json")),
        phoneImportOriginals::open,phoneImportOriginals::current,sourceStamp=phoneImportOriginals::stamp) {scope,_->
        library.scheduleImportRefresh(scope,io,api::libraryImportRefresh)
    }.also {imports->
        if(originalImportFixtureMode!=null) {
            val writes=originalImportFixtureMode=="fixture"
            imports.installTransport(api.originalImportTransport(writes),writes)
        }
    }
    internal val phoneFiles=com.soundq.android.data.device.PhoneFileActions(this)
    private val controllerOwner=lazy {com.soundq.android.playback.ControllerProjection(context)}
    internal val controller by controllerOwner
    private val playerArtworkOwner=lazy {com.soundq.android.product.artwork.SelectedPlayerArtwork(session,mediaClient,controller.state,::track,libraryArtwork,false)}
    internal val playerArtwork by playerArtworkOwner
    val jamAdmission=com.soundq.android.data.jam.JamAdmissionPort(session)
    private val presenceOwner=lazy {com.soundq.android.data.connect.DevicePresence(api,controller.state,io)}
    val presence by presenceOwner
    private val jamOwner=lazy {com.soundq.android.data.jam.JamHostRepository(api,presence,controller.state,jamAdmission,{ticket->controller.sendJamAdmission(ticket){jamAdmission.refused(ticket)}},io,directory)}
    val jam by jamOwner
    private val known=java.util.concurrent.ConcurrentHashMap<TrackId,Pair<AccountScope,Track>>()
    init {localUnlock.loadBeforeRestore();var revision=library.state.value.pageRevision;io.launch {
        library.state.collect {accepted->if(accepted.pageRevision!=revision){revision=accepted.pageRevision;library.projectionScope(accepted)?.let {discovery.libraryChanged(it)}}}
    }}
    fun start() {
        phoneAudio.start();presence.start();jam.start()
        observeOriginalImports()
        io.launch {appearancePreferences.load();djModePreferences.load();keyNotationPreferences.load();queueSettings.load();storagePreferences.load();listeningPreferences.load();crossfadePreferences.load();swipeQueuePreferences.load();if(session.state.value !is AuthState.LocalLocked)api.restore()}
        io.launch {session.state.collect {if(it !is AuthState.SignedIn){presence.retire();jam.retire()}}}
    }
    internal fun observeOriginalImports() = io.launch {
        originalImports.load() // Preserve journal custody even when fixtures are disabled.
        if (originalImports.enabled) session.state.combine(session.scopeRevision) {auth,_->auth}.collect { auth ->
            if(auth is AuthState.SignedIn) session.capture()?.let(originalImports::reconcileRestored)
        }
    }
    fun rememberTracks(tracks:List<Track>) {val scope=session.capture() ?: return;tracks.forEach {known[it.id]=scope to it}}
    internal fun rememberCatalogTrack(scope: AccountScope, track: Track) = synchronized(session) {
        if (session.remoteCurrent(scope)) known[track.id] = scope to track
    }
    /** Read existing account-bound acknowledgements only. Restored queue metadata needs no new API fetch. */
    fun track(id:TrackId):Track? {
        val libraryTrack=library.state.value.rows.singleOrNull {it.id==id}?.let {row->
            library.captureTrack(row)?.takeIf {library.owns(it)}?.track
        }
        val playlistTrack=playlistDetail.capturePlayback()?.detail?.tracks?.singleOrNull {it.id==id}
        val remembered=known[id]?.takeIf {session.current(it.first)}?.second
        return libraryTrack ?: playlistTrack ?: remembered
    }
    fun retireCatalog() {retireCatalog(false)}
    internal fun retireCatalogAfterPlaybackAccount() {retireCatalog(true)}
    private fun retireCatalog(preserveCurrentLibrary:Boolean) {playlistSync.retire();contextStarts.retire();harmonic.retire();playlistBlend.retireAccount();timeline.retire();known.clear();trackDetails.retire();downloads.retire();if(preserveCurrentLibrary)library.retireObsolete()else library.retire();playlists.retire();playlistDetail.retire();playlistManagement.retire();playlistOrder.retire();queuePlaylist.retire();playlistMembership.retire();home.retire();imports.retire();discovery.retire();if(preserveCurrentLibrary){catalogEdits.retireObsolete();musicAdds.retireObsolete()}else{catalogEdits.retire();musicAdds.retire()};catalog.retire();acquisition.retire()}
    override fun close() {podcasts.close();phoneAudio.close();if(playerArtworkOwner.isInitialized())playerArtwork.close();libraryArtwork.close();autoArtworkLoader.close();if(presenceOwner.isInitialized())presence.close();if(jamOwner.isInitialized())jam.close();if(controllerOwner.isInitialized())controller.close();io.cancel();retireCatalog()}
    private fun keystoreKey():SecretKey {
        val store=KeyStore.getInstance("AndroidKeyStore").apply {load(null)}
        val alias="soundq.session.aes.v1"
        (store.getKey(alias,null) as? SecretKey)?.let {return it}
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES,"AndroidKeyStore").apply {
            init(KeyGenParameterSpec.Builder(alias,KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).setKeySize(256).build())
        }.generateKey()
    }
}
