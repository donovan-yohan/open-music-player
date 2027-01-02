package com.soundq.android.data.imports

import com.soundq.android.data.*
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.*

/** Facts about a bounded, session-local batch, never all server imports. */
@ConsistentCopyVisibility
data class ImportBatchProgress internal constructor(val identity:Long,val active:Int,val complete:Int,val failed:Int,val unknown:Int,val needsChecking:Boolean=false,
    // Structural UI state must replace an equal-count publication from a retired observation.
    private val observation:Any?=null)

/** Observation only. Its sole owner is ImportRepository, not a route or player. */
internal class ImportProgressObservation(private val session:AccountSession,private val api:SoundQApi) {
    internal var clock:()->Long={System.nanoTime()/1_000_000}
    private val mutable=MutableStateFlow<ImportBatchProgress?>(null)
    val state:StateFlow<ImportBatchProgress?> = mutable
    // Last exact read per job. Rows keep their outcome after the batch strip is dismissed or dwells out.
    private val jobFacts=MutableStateFlow<Map<String,ImportStatus?>>(emptyMap())
    val jobs:StateFlow<Map<String,ImportStatus?>> = jobFacts
    internal class Lease(val scope:AccountScope,val floor:Long) {
        val handled=mutableSetOf<Long>()
        val seenJobs=mutableSetOf<java.util.UUID>()
        /** The same visit continues after a credential save, with its receipts and limits. */
        fun continued()=Lease(scope,floor).also {it.handled.addAll(handled);it.seenJobs.addAll(seenJobs)}
    }
    /** Each job owns its limits: a slow or older neighbour must not end its tracking. */
    private class Fact(val id:ImportJobId,var since:Long) {
        var status:ImportStatus?=null;var attempted=false;var readAt=0L
        var reads=0;var misses=0;var lapsed=false
        /** Moves when another read settles the job, so an older answer still in flight cannot undo it. */
        var revision=0
        fun renew(now:Long) {since=now;reads=0;misses=0;lapsed=false}
    }
    private var owner:AccountScope?=null
    private var lease:Lease?=null
    private var visit:Pair<Visibility,Lease>?=null
    /** The app came to the front, signed in. Adds from before a restart are looked for then. */
    @Volatile internal var arrived:(AccountScope)->Unit={}
    private val facts=linkedMapOf<java.util.UUID,Fact>()
    private val uncertain=mutableSetOf<Long>()
    // Dismissing the strip hides a batch. Its rows still need each unsettled job's outcome.
    private val quiet=linkedMapOf<java.util.UUID,Fact>()
    // Exact jobs the repository acknowledged. A source receipt is accepted once for its decision and
    // again for its job, so a journal pass between the two cannot be the only way to learn of the job.
    private val expected=MutableStateFlow<Set<java.util.UUID>>(emptySet())
    private var checking=false
    private var identity=0L
    private var started=false
    private var terminal:Long?=null
    private val news=MutableStateFlow(0L)
    private val active=setOf(ImportStatus.Queued,ImportStatus.Downloading,ImportStatus.Processing,ImportStatus.Uploading)
    private fun tracked()=facts.values+quiet.values
    /** Time until this job's next read, or null when nothing more will be read for it. */
    private fun waits(fact:Fact):Long?=when {
        !fact.attempted->0L
        fact.misses>0->(POLL_MS shl fact.misses)-(clock()-fact.readAt)
        fact.status in active->POLL_MS-(clock()-fact.readAt)
        else->null
    }
    private fun spent(fact:Fact)=fact.attempted&&(fact.reads>=MAX_READS||clock()-fact.since>=EXPIRY_MS)
    private fun lapse(fact:Fact) {fact.status=null;fact.attempted=true;fact.misses=0;fact.lapsed=true}

    private data class Visibility(val foreground:Boolean,val generation:Long)
    private val visibility=MutableStateFlow(Visibility(false,0L))
    private val foreground get()=visibility.value.foreground
    @Synchronized fun visible(value:Boolean) {
        val previous=visibility.value
        if(!value)pause() // Fence blocking work immediately, before the worker can collect a restart.
        if(previous.foreground!=value)visibility.value=Visibility(value,previous.generation+1)
    }
    @Synchronized fun follow(id:ImportJobId) {expected.value+=java.util.UUID.fromString(id.value)}
    @Synchronized fun unfollow(id:ImportJobId) {
        val key=java.util.UUID.fromString(id.value)
        expected.value-=key;quiet.remove(key);jobFacts.value-=id.value
        if(facts.remove(key)==null)return
        // A batch of nothing but this job has nothing left to tell.
        if(facts.isEmpty()&&uncertain.isEmpty()&&!checking&&expected.value.isEmpty())clear()
        lease?.let(::publish)
    }
    private fun forget() {visit=null;clear();quiet.clear();expected.value=emptySet();jobFacts.value=emptyMap()}
    /** Worker-only journal snapshot. Old receipts are a boundary, never lifetime totals. */
    fun open():Lease? {
        val admission=synchronized(this){visibility.value.takeIf {it.foreground}} ?: return null
        val scope=session.capture()?.takeIf(session::remoteCurrent) ?: return null
        val floor=try {api.intakeReceipts.entries(session.endpoint.identity,scope.accountId).lastOrNull()?.operation ?: 0L}
            catch(_:Exception){return null} // Existing Imports retains rejected-store recovery.
        return synchronized(this) {
            if(visibility.value!=admission||!session.remoteCurrent(scope))return null
            if(owner?.let(session::remoteCurrent)!=true&&owner!=null)forget()
            owner=scope
            val previous=visit?.takeIf {(seen,old)->seen==admission&&session.remoteCurrent(old.scope)}?.second
            (previous?.continued() ?: Lease(scope,floor)).also {next->
                next.seenJobs.addAll(facts.keys+quiet.keys);lease=next;visit=admission to next
                // A return to the foreground revalidates active or previously unavailable facts. Nothing was
                // read in the background, so that time does not count against a job.
                if(previous==null)tracked().filter {it.status in active||it.status==null}.forEach {it.attempted=false;it.renew(clock())}
                publish(next)
            }
        }
    }
    @Synchronized fun current(candidate:Lease)=foreground&&lease===candidate&&session.remoteCurrent(candidate.scope)
    @Synchronized fun pause(candidate:Lease?=lease) {if(lease===candidate){lease=null;mutable.value=null}}
    @Synchronized fun retire() {lease=null;owner=null;forget()}
    private fun clear() {facts.clear();uncertain.clear();checking=false;started=false;terminal=null;mutable.value=null}

    fun receipts(candidate:Lease) {
        if(!current(candidate))return
        val rows=try {api.intakeReceipts.entries(session.endpoint.identity,candidate.scope.accountId)}
            catch(_:Exception){synchronized(this){if(current(candidate)){checking=true;begin();publish(candidate)}};return}
        synchronized(this) {
            if(!current(candidate))return
            for(row in rows) {
                // Renewed leases exclude history, not settlement of uncertainty this owner already observed.
                if((row.operation<=candidate.floor&&row.operation !in uncertain)||row.operation in candidate.handled||row.kind !in setOf("download","source","queue"))continue
                if(candidate.handled.size>=MAX_RECEIPTS){checking=true;begin();break}
                if(row.phase=="uncertain") {begin();if(uncertain.size<MAX_JOBS)uncertain.add(row.operation)else checking=true}
                if(row.phase !in setOf("accepted","refused"))continue
                candidate.handled.add(row.operation);uncertain.remove(row.operation)
                // Receipt settlement is not a job observation; decision-only/refused rows add no counts.
                if(row.phase!="accepted"||row.job==null) {
                    // Retire an empty settled episode before a later row can begin another one.
                    if(facts.isEmpty()&&uncertain.isEmpty()&&!checking)clear()
                    continue
                }
                val id=ImportJobId(row.job)
                val key=java.util.UUID.fromString(id.value)
                if(key in candidate.seenJobs)continue
                begin()
                if(facts.size>=MAX_JOBS||candidate.seenJobs.size>=MAX_RECEIPTS){checking=true;continue}
                candidate.seenJobs.add(key);facts[key]=Fact(id,clock());terminal=null
            }
            for(key in expected.value-candidate.seenJobs) {
                begin()
                if(facts.size>=MAX_JOBS||candidate.seenJobs.size>=MAX_RECEIPTS){checking=true;break}
                candidate.seenJobs.add(key);facts[key]=Fact(ImportJobId(key.toString()),clock());terminal=null
            }
            expected.value-=candidate.seenJobs
            publish(candidate)
        }
    }
    private fun begin() {if(!started){identity++;started=true;terminal=null}}

    /** One initial exact read per admitted job; paced reads while it runs, and a few spaced retries after a failed read. */
    fun refresh(candidate:Lease) {
        val due=synchronized(this) {
            advance(candidate)
            if(!current(candidate))return
            tracked().filter {fact->waits(fact)?.let {it<=0}==true}
        }
        for(fact in due) {
            fun valid()=synchronized(this){observing(candidate,fact)}
            // Reads run one at a time. Waiting behind a slow neighbour is not this job's time.
            val revision=synchronized(this){if(!observing(candidate,fact))null else {
                if(fact.reads++==0)fact.since=clock()
                fact.readAt=clock();fact.revision
            }} ?: continue
            val result=runCatching {if(!valid())throw SafeFailure(SafeFailure.Reason.Retired);api.importJob(candidate.scope,fact.id,::valid)}
            synchronized(this) {
                if(valid()&&fact.revision==revision) {
                    fact.attempted=true
                    // A dropped or refused read says nothing about the job. An unreadable answer is not retried.
                    if((result.exceptionOrNull() as? SafeFailure)?.reason in retryable&&fact.misses<MAX_MISSES)fact.misses++
                    else {fact.status=result.getOrNull()?.takeIf {it.id==fact.id}?.status;fact.misses=0}
                    publish(candidate)
                }
            }
        }
        synchronized(this){advance(candidate)}
    }
    /** Another exact read, such as an explicit check in Imports, settles or resumes the same job. */
    @Synchronized fun observed(scope:AccountScope,rows:List<ImportJob>) {
        if(!session.remoteCurrent(scope)||owner?.let(session::remoteCurrent)!=true)return
        for(job in rows) {
            val key=java.util.UUID.fromString(job.id.value)
            val known=facts[key] ?: quiet[key]
            if(known==null&&job.id.value !in jobFacts.value||known?.status==job.status&&known.misses==0)continue
            // A job whose strip already left is followed again only while it runs.
            val fact=known ?: Fact(job.id,clock()).also {if(job.status in active){quiet[key]=it;lease?.seenJobs?.add(key)}}
            fact.revision++;fact.renew(clock());fact.status=job.status;fact.attempted=true;fact.readAt=clock()
            jobFacts.value+=job.id.value to job.status
        }
        lease?.let(::publish);news.value++
    }
    private fun observing(candidate:Lease,fact:Fact)=current(candidate)&&tracked().any {it===fact}
    @Synchronized fun advance(candidate:Lease) {
        if(!current(candidate))return
        tracked().filter {waits(it)!=null&&spent(it)}.forEach(::lapse)
        if(terminal?.let {clock()-it>=DWELL_MS}==true)clear()
        publish(candidate)
    }
    private fun publish(candidate:Lease) {
        if(!current(candidate))return
        // A job whose first read is still being retried has no outcome to show yet.
        tracked().filter {it.attempted&&(it.status!=null||it.misses==0)}.takeIf {it.isNotEmpty()}?.let {read->jobFacts.value+=read.associate {it.id.value to it.status}}
        quiet.values.removeAll {waits(it)==null&&it.status!=null}
        val completed=facts.values.count {it.status==ImportStatus.Complete}
        if(facts.isEmpty()&&uncertain.isEmpty()&&!checking){mutable.value=null;return}
        if(facts.isNotEmpty()&&completed==facts.size&&uncertain.isEmpty()&&!checking) {
            if(terminal==null)terminal=clock()
        } else terminal=null
        mutable.value=ImportBatchProgress(identity,facts.values.count {it.status in active},completed,
            facts.values.count {it.status==ImportStatus.Failed},facts.values.count {it.status==null},checking||uncertain.isNotEmpty()||facts.values.any {it.lapsed},candidate)
    }
    @Synchronized fun nextDelay(candidate:Lease):Long? {
        if(!current(candidate))return null
        val next=tracked().mapNotNull {fact->waits(fact)?.let {minOf(it,EXPIRY_MS-(clock()-fact.since))}}.minOrNull()
        val dwell=terminal?.let {DWELL_MS-(clock()-it)}
        return listOfNotNull(next,dwell).minOrNull()?.coerceAtLeast(1)
    }
    @Synchronized fun owns(expected:ImportBatchProgress)=mutable.value===expected&&lease?.let(::current)==true
    @Synchronized fun dismiss(expected:ImportBatchProgress) {
        if(!owns(expected))return
        quiet.putAll(facts.filterValues {waits(it)!=null||it.status==null});clear()
        // Settled unknowns only wait for the next foreground check, so they leave first.
        quiet.values.sortedBy {waits(it)!=null}.take((quiet.size-MAX_JOBS).coerceAtLeast(0)).forEach {gone->
            quiet.values.removeAll {it===gone};jobFacts.value+=gone.id.value to null
        }
    }

    /** One binding owns auth acceptance, scope changes and every foreground incarnation. */
    suspend fun observe(events:Flow<Unit>) {
        // A credential save withholds the scope for a moment, which ends the lease. Its completion starts the next one.
        combine(session.scopeRevision,session.credentialSaveRevision,session.state,visibility) {revision,saved,auth,visible->listOf(revision,saved,auth) to visible}
            .collectLatest {(_,visible)->if(visible.foreground)observeLease(events) else pause()}
    }

    /** No idle timer. Events wake journal reconciliation; only active facts/dwell own a deadline. */
    private suspend fun observeLease(events:Flow<Unit>)=coroutineScope {
        val captured=open() ?: return@coroutineScope
        arrived(captured.scope)
        val wake=Channel<Unit>(Channel.CONFLATED)
        val signals=launch {merge(events,expected.map {},news.map {}).collect {wake.trySend(Unit)}}
        try {
            while(isActive&&current(captured)) {
                receipts(captured);refresh(captured)
                val wait=nextDelay(captured)
                if(wait==null)wake.receive() else withTimeoutOrNull(wait){wake.receive()}
            }
        } finally {signals.cancel();wake.close();pause(captured)}
    }
    companion object {
        const val MAX_JOBS=32
        const val MAX_RECEIPTS=256
        // Per job. Above EXPIRY_MS/POLL_MS, so a running job is followed for the full time.
        const val MAX_READS=240
        const val MAX_MISSES=3
        const val POLL_MS=3_000L
        const val DWELL_MS=2_500L
        const val EXPIRY_MS=10*60_000L
        // Retired: a credential save withheld the scope as the answer arrived, and this visit continues after it.
        private val retryable=setOf(SafeFailure.Reason.Network,SafeFailure.Reason.Refused,SafeFailure.Reason.Retired)
    }
}
