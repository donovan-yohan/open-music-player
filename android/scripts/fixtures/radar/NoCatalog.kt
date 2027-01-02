package com.soundq.android.data.discovery

import com.soundq.android.data.AccountScope
import com.soundq.android.data.SoundQApi

// These standalone hosts exercise the release-radar fallback, never a published index or music search.
interface CatalogEntry {
    fun entity(): DiscoveryEntity
}
interface CatalogPage {
    val next: Int?
    val results: List<CatalogEntry>
    fun append(page: CatalogPage): CatalogPage?
}
internal class NoCatalogSnapshot : Exception()
internal class MusicRouteMissing : Exception()
internal class MusicRefused : Exception()
internal enum class MusicMatch { Strong, Weak, None }
internal class MusicPage(val results: List<CatalogEntry>)
internal class MusicResults(val page: MusicPage) {
    val next: Int? get() = null
    val match get() = MusicMatch.None
    val liveAvailable get() = false
    val results get() = page.results
    fun more(page: MusicPage) = MusicResults(page)
    fun newer(page: MusicPage) = MusicResults(page)
}
internal val SoundQApi.musicReads get() = MissingMusic
internal object MissingMusic {
    fun served(scope: AccountScope, calls: DiscoveryCalls, valid: () -> Boolean) = false
    fun search(scope: AccountScope, query: String, kind: DiscoveryResultType, offset: Int, live: Boolean,
        calls: DiscoveryCalls, valid: () -> Boolean): MusicPage {
        check(valid())
        throw MusicRouteMissing()
    }
}
internal val SoundQApi.music get() = MissingCatalog(this)

internal class MissingCatalog(private val api: SoundQApi) {
    private fun unavailable(scope: AccountScope, valid: () -> Boolean): Nothing {
        check(api.session.remoteCurrent(scope) && valid())
        throw NoCatalogSnapshot()
    }

    fun releases(scope: AccountScope, offset: Int, calls: DiscoveryCalls, valid: () -> Boolean): CatalogPage =
        unavailable(scope, valid)

    fun search(scope: AccountScope, query: String, kind: DiscoveryResultType, offset: Int,
        calls: DiscoveryCalls, valid: () -> Boolean): CatalogPage = unavailable(scope, valid)
}
