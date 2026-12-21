package com.soundq.android.data

import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.*
import java.util.concurrent.atomic.AtomicBoolean

class LargeLibraryPlaybackTest {
    private class Store:SessionStore {
        override fun load(endpoint:ApiEndpoint):SecretTokens?=null
        override fun save(endpoint:ApiEndpoint,tokens:SecretTokens){}
        override fun clear(){}
    }
    private fun session()=AccountSession(ApiEndpoint.parse("https://fixture.invalid/api/v1"),Store()).also {
        check(it.accept(it.beginIntent(),SecretTokens("fixture","fixture","A")))
    }
    private fun rows(count:Int)=List(count){Track(TrackId(it+1L),"Same title","Fixture",durationMs=3000)}
    @Test fun libraryRowAcceptedStartIsIndependentOfAppendButNotRefinementOrMutation() {
        val all=rows(41)
        var fail=false
        val repo=LibraryRepository(session(),{_,_,offset->
            if(fail&&offset==20)throw SafeFailure(SafeFailure.Reason.Network)
            LibraryPage(all.drop(offset).take(20),41,20,offset)
        },{_,_,_->})
        repo.refine(LibraryQuery())
        val shown=repo.state.value
        val original=checkNotNull(repo.capturePlayback(shown.rows,4))
        assertEquals(all to 4,repo.playback(original))
        val request=checkNotNull(repo.claimNextPage(shown){true})
        assertTrue(repo.state.value.loading)
        val selected=checkNotNull(repo.capturePlayback(shown.rows,4))
        assertEquals(all,repo.preparedPlayback(selected))
        assertNull(repo.captureTrack(shown.rows[4])) // no edit, swipe, or download while appending
        fail=true
        repo.executeNextPage(request)
        assertTrue(repo.state.value.failedAppend)
        assertTrue(repo.ownsPlayback(selected))
        assertEquals(all,repo.preparedPlayback(checkNotNull(repo.capturePlayback(shown.rows,4))))
        assertNull(repo.captureTrack(shown.rows[4]))
        repo.claimRefinement(LibraryQuery())
        assertFalse(repo.ownsPlayback(selected))
        assertNull(repo.capturePlayback(shown.rows,4))
    }

    @Test fun libraryRowUsesCompleteAcknowledgementsWithoutRefetchingAnyMetadata() {
        for(count in listOf(1,20,500,501,1001)) {
            val all=rows(count)
            val offsets=mutableListOf<Int>()
            val query=LibraryQuery(text="同名",sort=LibrarySort.Title,ascending=true,genre="Literal")
            val repo=LibraryRepository(session(),{_,q,offset->
                assertEquals(query,q);offsets+=offset
                LibraryPage(all.drop(offset).take(20),count,20,offset)
            },{_,_,_->})
            repo.refine(query)
            while(!repo.state.value.endReached)repo.loadMore()
            val shown=repo.state.value
            val before=offsets.toList()
            val last=checkNotNull(repo.capturePlayback(shown.rows,count-1))
            assertEquals(all to count-1,repo.playback(last))
            assertSame(shown,repo.state.value)
            assertEquals("A tap repeated the accepted Library scan for $count rows",before,offsets)
        }
    }

    @Test fun libraryRowReusesCompleteProjectionAndOnlyTheMatchingPartialQueryScan() {
        val session=session();val all=rows(101);val offsets=mutableListOf<Int>()
        var corpus=all
        val repo=LibraryRepository(session,{_,_,offset->
            offsets+=offset;LibraryPage(corpus.drop(offset).take(20),corpus.size,20,offset)
        },{_,_,_->})
        repo.refine(LibraryQuery())
        val first=repo.state.value
        val capture=checkNotNull(repo.capturePlayback(first.rows,1))
        assertEquals(all to 1,repo.playback(capture));assertSame(first,repo.state.value)
        val afterScan=offsets.toList()
        repo.loadMore()
        val later=checkNotNull(repo.capturePlayback(repo.state.value.rows,38))
        assertEquals(all to 38,repo.playback(later))
        assertEquals("A compatible append must not restart the completed scan",afterScan+20,offsets)
        corpus=all.map {it.copy(title="Replacement ${it.id.value}")}
        repo.refreshObserved(session.capture()!!,repo.state.value)
        assertFalse(repo.ownsPlayback(capture));assertFalse(repo.ownsPlayback(later))
        assertNull(repo.playback(later))
        repo.completeProjection(repo.state.value)
        val complete=repo.state.value
        assertTrue(complete.completeProjection)
        val before=offsets.toList()
        assertEquals(corpus to 100,repo.playback(checkNotNull(repo.capturePlayback(complete.rows,100))))
        assertSame(complete,repo.state.value);assertEquals(before,offsets)
    }

    @Test fun libraryRowNeverAdoptsAnInvalidPageHistoryOrUnrepresentableMetadata() {
        for(kind in listOf("offset","limit","total","duplicate","omission","oversized","duration","capacity","min-bytes")) {
            val all=rows(4)
            var reads=0
            val repo=LibraryRepository(session(),{_,_,offset->
                reads++
                val page=LibraryPage(all.drop(offset).take(2),4,2,offset)
                when {
                    offset==0&&kind=="capacity"->page.copy(total=Int.MAX_VALUE)
                    offset==0&&kind=="min-bytes"->page.copy(total=com.soundq.android.playback.QueuePolicy.MAX_LOGICAL_TRACKS)
                    offset==0->page
                    kind=="offset"->page.copy(offset=1)
                    kind=="limit"->page.copy(limit=1)
                    kind=="total"->page.copy(total=5)
                    kind=="duplicate"->LibraryPage(listOf(all[1],all[3]),4,2,offset)
                    kind=="omission"->page.copy(tracks=page.tracks.take(1))
                    kind=="oversized"->page.copy(tracks=page.tracks.map {it.copy(title="x".repeat(100000))})
                    else->page.copy(tracks=page.tracks.map {it.copy(durationMs=-1)})
                }
            },{_,_,_->})
            repo.refine(LibraryQuery());if(kind!="capacity" && kind!="min-bytes")repo.loadMore()
            val state=repo.state.value;val before=reads
            val capture=checkNotNull(repo.capturePlayback(state.rows,0))
            assertTrue(kind,runCatching {repo.playback(capture)}.isFailure)
            assertEquals("Known invalid $kind was refetched instead of refused",before,reads)
            assertSame(state,repo.state.value)
        }
    }

    @Test fun libraryRowHeldScanCannotPublishAcrossMutationOrSameQueryReadback() {
        for(action in listOf("claim","refresh","changed-append")) {
            val session=session();val entered=CountDownLatch(1);val release=CountDownLatch(1)
            var corpus=rows(61).map {it.copy(liked=false)}
            val hold=AtomicBoolean(false)
            val repo=LibraryRepository(session,{_,_,offset->
                val frozen=corpus
                if(offset==20&&hold.compareAndSet(true,false)){entered.countDown();check(release.await(5,TimeUnit.SECONDS))}
                LibraryPage(frozen.drop(offset).take(20),frozen.size,20,offset)
            },{_,_,_->})
            repo.refine(LibraryQuery());val shown=repo.state.value;val scope=session.capture()!!
            val capture=checkNotNull(repo.capturePlayback(shown.rows,2));hold.set(true)
            val pool=Executors.newSingleThreadExecutor()
            try {
                val work=pool.submit<Pair<List<Track>,Int>?> {repo.playback(capture)}
                assertTrue(entered.await(5,TimeUnit.SECONDS))
                corpus=corpus.mapIndexed {index,row->if(index<20)row else row.copy(title="Updated")}
                when(action) {
                    "claim"->{
                        val like=checkNotNull(repo.claimLike(checkNotNull(repo.offerLike(scope,shown.rows.first().id))))
                        assertNull(repo.capturePlayback(shown.rows,2))
                        repo.abandonLike(like)
                    }
                    "refresh"->repo.refreshObserved(scope,shown)
                    else->repo.loadMore()
                }
                release.countDown()
                assertNull(action,work.get(5,TimeUnit.SECONDS))
                val next=repo.state.value
                assertEquals(corpus to 2,repo.playback(checkNotNull(repo.capturePlayback(next.rows,2))))
                assertSame(next,repo.state.value)
            } finally {release.countDown();pool.shutdownNow();assertTrue(pool.awaitTermination(5,TimeUnit.SECONDS))}
        }
    }

    @Test fun completeCapturedQueryKeepsExactLaterRowAndDoesNotChangeBrowseAcknowledgement() {
        for(count in listOf(500,501,12037)) {
            val all=rows(count);val offsets=mutableListOf<Int>();val queries=mutableListOf<LibraryQuery>()
            val repo=LibraryRepository(session(),{_,q,offset->offsets+=offset;queries+=q;LibraryPage(all.drop(offset).take(100),count,100,offset)},{_,_,_->})
            val query=LibraryQuery(text="captured",sort=LibrarySort.Added,ascending=true,liked=true)
            repo.refine(query);repeat(5){repo.loadMore()}
            val state=repo.state.value;val selected=state.rows.lastIndex
            val capture=repo.capturePlayback(state.rows,selected)!!
            val complete=repo.playback(capture)!!
            assertEquals(all,complete.first);assertEquals(selected,complete.second)
            assertEquals(state.rows[selected],complete.first[complete.second]);assertSame(state,repo.state.value)
            assertTrue(queries.all {it==query});assertEquals((0 until count step 100).toList(),offsets.takeLast((count+99)/100))
        }
    }
    @Test fun libraryRowMixedProjectionWithDifferentOrderRetiresTheCapturedSelection() {
        val all=rows(41);var order=all
        val repo=LibraryRepository(session(),{_,_,offset->
            LibraryPage(order.drop(offset).take(20),order.size,20,offset)
        },{_,_,_->})
        repo.refine(LibraryQuery());val shown=repo.state.value
        val old=checkNotNull(repo.capturePlayback(shown.rows,10))
        order=all.reversed()
        repo.completeProjection(shown)
        assertFalse(repo.ownsPlayback(old));assertNull(repo.playback(old))
        assertEquals(order to 10,repo.playback(checkNotNull(repo.capturePlayback(repo.state.value.rows,10))))
    }

    @Test fun repeatedRawLibraryMembershipIsRefusedInsteadOfCertifyingAnIncompleteContext() {
        // Library membership has unique IDs. Repeated recording occurrences are
        // legal in the canonical queue, not evidence of a complete offset scan.
        val all=rows(501).toMutableList().apply {this[500]=this[0].copy()}
        val repo=LibraryRepository(session(),{_,_,offset->LibraryPage(all.drop(offset).take(100),all.size,100,offset)},{_,_,_->})
        repo.refine(LibraryQuery());val state=repo.state.value
        val capture=repo.capturePlayback(state.rows,4)!!
        assertTrue(runCatching {repo.playback(capture)}.isFailure)
        assertSame(state,repo.state.value)
    }
    @Test fun heldPagingIsRetiredByCancelQueryAbaSameAccountReplacementAndLogout() {
        for(action in listOf("cancel","query","same-account","logout")) {
            val session=session();val entered=CountDownLatch(1);val release=CountDownLatch(1);val live=AtomicBoolean(true)
            val all=rows(12037);var holding=false
            val repo=LibraryRepository(session,{_,_,offset->
                if(holding&&offset==100){entered.countDown();check(release.await(5,TimeUnit.SECONDS))}
                LibraryPage(all.drop(offset).take(100),all.size,100,offset)
            },{_,_,_->})
            repo.refine(LibraryQuery());val capture=repo.capturePlayback(repo.state.value.rows,4)!!;holding=true
            val executor=Executors.newSingleThreadExecutor()
            try {
                val task=executor.submit<Pair<List<Track>,Int>?> {repo.playback(capture){live.get()}}
                assertTrue(entered.await(5,TimeUnit.SECONDS))
                when(action) {
                    "cancel"->live.set(false)
                    "query"->{repo.refine(LibraryQuery(text="B"));repo.refine(LibraryQuery())}
                    "same-account"->session.accept(session.beginIntent(),SecretTokens("new","new","A"))
                    else->session.retire()
                }
                release.countDown();assertNull(task.get(5,TimeUnit.SECONDS))
                if(action=="query")assertFalse(repo.ownsPlayback(capture))
            }finally {release.countDown();executor.shutdownNow()}
        }
    }
    @Test fun changedTotalShortPageOmittedMemberAndBudgetExcessAreRefusedNotTruncated() {
        for(kind in listOf("total","empty","omitted","budget","reordered")) {
            val all=rows(501);var playback=false
            val repo=LibraryRepository(session(),{_,_,offset->
                val page=all.drop(offset).take(100)
                when {
                    playback&&offset==100&&kind=="total"->LibraryPage(page,502,100,offset)
                    playback&&offset==100&&kind=="empty"->LibraryPage(emptyList(),501,100,offset)
                    playback&&offset==100&&kind=="omitted"->LibraryPage(page.drop(1),501,100,offset,page.map {it.id.value})
                    playback&&kind=="budget"->LibraryPage(page.map {it.copy(title="x".repeat(30000))},501,100,offset)
                    playback&&kind=="reordered"->LibraryPage(page.reversed(),501,100,offset)
                    else->LibraryPage(page,501,100,offset)
                }
            },{_,_,_->})
            repo.refine(LibraryQuery());val state=repo.state.value;val capture=repo.capturePlayback(state.rows,4)!!;playback=true
            assertTrue(kind,runCatching {repo.playback(capture)}.isFailure);assertSame(state,repo.state.value)
        }
    }

    @Test fun collectionSourceGuardSurvivesConsumptionButNotRouteQueryMutationRowsOrScopeRetirement() {
        for(action in listOf("route","query","mutation","rows","scope")) {
            val session=session();val all=rows(1001).map {it.copy(liked=true)};var route=true
            val repo=LibraryRepository(session,{_,_,offset->LibraryPage(all.drop(offset).take(500),all.size,500,offset)},{_,_,_->})
            repo.refine(LibraryQuery())
            val expected=repo.state.value
            val request=repo.claimCollectionPlay(expected,current={route})!!
            assertFalse(repo.collectionPlaybackCurrent(request))
            repo.readCollection(request)
            var starts=0
            repo.startCollection(request){tracks,index->assertEquals(all,tracks);assertEquals(0,index);starts++;null}
            assertEquals(1,starts)
            repo.abandonCollection(request)
            assertTrue("Successful consume/abandon must not self-revoke",repo.collectionPlaybackCurrent(request))
            when(action) {
                "route"->route=false
                "query"->{repo.refine(LibraryQuery(text="other"));repo.refine(LibraryQuery())}
                "mutation"->assertNotNull(repo.claimLike(repo.offerLike(session.capture()!!,expected.rows[0].id)!!))
                "rows"->repo.loadMore()
                else->session.accept(session.beginIntent(),SecretTokens("new","new","A"))
            }
            assertFalse(action,repo.collectionPlaybackCurrent(request))
        }
    }
}
