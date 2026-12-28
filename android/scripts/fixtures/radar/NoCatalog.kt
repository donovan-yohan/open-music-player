package com.soundq.android.data.discovery

import com.soundq.android.data.AccountScope
import com.soundq.android.data.SoundQApi

// These standalone hosts exercise the release-radar fallback, never a published index.
interface CatalogEntry {
    fun entity(): DiscoveryEntity
}
interface CatalogPage {
    val next: Int?
    val results: List<CatalogEntry>
    fun append(page: CatalogPage): CatalogPage?
}
internal class NoCatalogSnapshot : Exception()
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
