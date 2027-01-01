package db

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"sync"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/metadataindex"
	"github.com/openmusicplayer/backend/internal/storage"
)

// RadioAcquirer returns a verified full download. Provider selection, grants
// and personal retention are separate from acquiring the shared object.
type RadioAcquirer func(context.Context, string, int) (catalog.Download, error)

// Queue state lives in Postgres. Waking a worker is just a latency hint:
// restarts, dropped signals and two listeners racing for a song are normal.
type RadioPool struct {
	db      *DB
	index   *metadataindex.Index
	store   RadioStore
	lookup  func(context.Context, catalog.Record) ([]catalog.Source, bool)
	acquire RadioAcquirer
	notify  chan struct{}
}

type RadioStore interface {
	catalog.AudioStore
	PutCatalogObject(context.Context, string, []byte) error
	DeleteObject(context.Context, string) error
}

func NewRadioPool(d *DB, index *metadataindex.Index, s RadioStore, lookup func(context.Context, catalog.Record) ([]catalog.Source, bool), acquire RadioAcquirer) *RadioPool {
	return &RadioPool{db: d, index: index, store: s, lookup: lookup, acquire: acquire, notify: make(chan struct{}, 3)}
}

func (p *RadioPool) wake() {
	for range cap(p.notify) {
		select {
		case p.notify <- struct{}{}:
		default:
			return
		}
	}
}

// Leave a Discover slot available for a manual audition, even during a skip.
// A slow preset cannot occupy either of the reserved playback lanes.
func (p *RadioPool) Start(parent context.Context) func() {
	ctx, cancel := context.WithCancel(parent)
	var wg sync.WaitGroup
	for priority := 1; priority <= 3; priority++ {
		wg.Go(func() {
			tick := time.NewTicker(3 * time.Second)
			defer tick.Stop()
			for ctx.Err() == nil {
				job, err := p.claim(ctx, priority)
				if err == nil {
					p.prepare(ctx, job)
					continue
				}
				if !errors.Is(err, sql.ErrNoRows) && ctx.Err() == nil {
					slog.Warn("Radio queue read failed")
				}
				select {
				case <-ctx.Done():
					return
				case <-tick.C:
				case <-p.notify:
				}
			}
		})
	}
	wg.Go(func() {
		tick := time.NewTicker(10 * time.Minute)
		defer tick.Stop()
		for ctx.Err() == nil {
			if err := p.Sweep(ctx); err != nil && ctx.Err() == nil {
				slog.Warn("Radio cache cleanup deferred")
			}
			select {
			case <-ctx.Done():
				return
			case <-tick.C:
			}
		}
	})
	return func() { cancel(); wg.Wait() }
}

type radioJob struct {
	source, lease string
	song          catalog.Record
	priority      int
}

func (p *RadioPool) claim(ctx context.Context, minPriority int) (radioJob, error) {
	var job radioJob
	var data []byte
	err := p.db.QueryRowContext(ctx, `WITH choice AS (
  SELECT source_id FROM radio_media m WHERE priority >= $1 AND origin_id IS NULL
    AND (lease_until IS NULL OR lease_until<now()) AND (retry_at IS NULL OR retry_at<=now())
    AND EXISTS(SELECT 1 FROM radio_offers o WHERE o.source_id=m.source_id AND o.expires_at>now())
    AND EXISTS(SELECT 1 FROM radio_origins WHERE enabled AND provider<>'local' AND expires_at>now())
  ORDER BY priority DESC,requested_at,source_id FOR UPDATE SKIP LOCKED LIMIT 1)
 UPDATE radio_media m SET lease=gen_random_uuid(),lease_until=now()+interval '90 seconds',retry_at=NULL
 FROM choice c WHERE c.source_id=m.source_id RETURNING m.source_id,m.lease,m.record,m.priority`, minPriority).Scan(&job.source, &job.lease, &data, &job.priority)
	if err == nil {
		err = json.Unmarshal(data, &job.song)
	}
	return job, err
}

func (p *RadioPool) prepare(parent context.Context, job radioJob) {
	ctx, cancel := context.WithTimeout(parent, 40*time.Second)
	defer cancel()
	if p.resolve(ctx, job) == nil {
		return
	}
	if parent.Err() != nil {
		return
	} // the next process can reclaim the lease
	// Replace a missed foreground or lookahead pick with one spare. Only
	// inspect the next two positions. A failed spare cannot start a cascade.
	_, err := p.db.ExecContext(parent, `WITH missed AS (
 UPDATE radio_media SET priority=0,retry_at=now()+interval '15 minutes',lease=NULL,lease_until=NULL
 WHERE source_id=$1 AND lease=$2 AND origin_id IS NULL RETURNING source_id
), spare AS (
 SELECT m.source_id FROM missed JOIN radio_offers a USING(source_id)
 JOIN radio_offers b ON b.user_id=a.user_id AND b.source_id=a.successor AND b.expires_at>now()
 CROSS JOIN LATERAL (VALUES(1,b.source_id),(2,b.successor)) n(depth,id)
 JOIN radio_media m ON m.source_id=n.id
 WHERE $3>=2 AND a.expires_at>now() AND m.priority=0 AND m.origin_id IS NULL AND m.lease IS NULL
   AND (m.retry_at IS NULL OR m.retry_at<=now())
   AND EXISTS(SELECT 1 FROM radio_offers o WHERE o.source_id=m.source_id AND o.user_id=a.user_id AND o.expires_at>now())
 ORDER BY n.depth,m.requested_at LIMIT 1 FOR UPDATE OF m SKIP LOCKED)
 UPDATE radio_media SET priority=1,requested_at=now() FROM spare WHERE radio_media.source_id=spare.source_id`, job.source, job.lease, job.priority)
	if err != nil {
		slog.Warn("Radio retry not recorded")
	}
}

type radioOrigin struct {
	id, rights string
	until      time.Time
}

// An ordinary YouTube watch link and its Music alias identify one upload.
// Give the other provider a turn before spending the budget on a second
// upload from the same one, preserving search order within each group.
func radioUploads(mbid string, choices []catalog.Source) []catalog.Source {
	seen := make(map[string]bool)
	providers := make(map[string]bool)
	var first, rest []catalog.Source
	for _, choice := range choices {
		link, ok := catalog.Link(mbid, choice.URL, choice.Match == "linked")
		if !ok || link.SourceID != choice.SourceID || link.Provider != choice.Provider || link.Match != choice.Match || seen[link.SourceID] {
			continue
		}
		seen[link.SourceID] = true
		if providers[link.Provider] {
			rest = append(rest, link)
		} else {
			providers[link.Provider] = true
			first = append(first, link)
		}
	}
	return append(first, rest...)
}

func (p *RadioPool) resolve(ctx context.Context, job radioJob) error {
	if !radioFacts(job.song) || p.acquire == nil || p.lookup == nil {
		return catalog.ErrUnavailable
	}
	find, done := context.WithTimeout(ctx, 9*time.Second)
	choices, _ := p.lookup(find, job.song)
	done()
	attempted := 0
	for _, link := range radioUploads(job.song.MBID, choices) {
		if ctx.Err() != nil || attempted >= 2 {
			break
		}
		var origin radioOrigin
		err := p.db.QueryRowContext(ctx, `SELECT p.id,p.rights_ref,p.expires_at FROM radio_origins p
    WHERE p.provider=$1 AND p.enabled AND p.expires_at>clock_timestamp()
    AND EXISTS (SELECT 1 FROM radio_offers o JOIN radio_media m USING(source_id)
      WHERE o.source_id=$2 AND o.expires_at>now() AND m.lease=$3 AND m.lease_until>now()
      AND NOT EXISTS(SELECT 1 FROM catalog_source_rejections x WHERE x.recording_id=m.recording_id AND x.user_id=o.user_id AND x.source_id IN ($4,m.source_id)))`, link.Provider, job.source, job.lease, link.SourceID).Scan(&origin.id, &origin.rights, &origin.until)
		if errors.Is(err, sql.ErrNoRows) {
			continue
		}
		if err != nil {
			return err
		}
		attempted++
		d, err := p.acquire(ctx, link.URL, job.song.DurationMS)
		if err != nil || !storage.IsDownloadSourceKey(d.Key) || !d.Matches(job.song.DurationMS) {
			continue
		}
		a := catalog.Audio{RecordingID: job.song.MBID, SourceID: job.source, CanSave: true, Expires: origin.until,
			Key: d.Key, SHA256: d.SHA256, Size: d.Size, Rate: d.Rate, Frames: d.Frames}
		err = p.publishSong(ctx, job, origin, link.SourceID, a)
		if !errors.Is(err, catalog.ErrInvalid) {
			return err
		}
	}
	return catalog.ErrNotFound
}

// Only explicitly attached local files come in as bytes. Network sources
// already have a verified object; never PUT a copy for a Radio grant.
func (p *RadioPool) storeLocalSong(ctx context.Context, job radioJob, origin radioOrigin, data []byte) error {
	if len(data) == 0 || len(data) > catalog.MaxSongBytes {
		return catalog.ErrInvalid
	}
	a := catalog.Audio{RecordingID: job.song.MBID, SourceID: job.source, CanSave: true, Expires: origin.until, Size: int64(len(data)), Key: storage.NewCatalogKey(), SHA256: fmt.Sprintf("sha256:%x", sha256.Sum256(data))}
	var err error
	a.Rate, a.Frames, err = catalog.Inspect(data, a.SHA256)
	if err != nil {
		return catalog.ErrInvalid
	}
	if !(catalog.Download{Rate: a.Rate, Frames: a.Frames}).Matches(job.song.DurationMS) {
		return catalog.ErrInvalid
	}
	if _, err = p.db.ExecContext(ctx, `INSERT INTO radio_retirements(storage_key,after_at) VALUES ($1,now()+interval '1 hour')`, a.Key); err != nil {
		return err
	}
	if err = p.store.PutCatalogObject(ctx, a.Key, data); err != nil {
		return err
	}
	return p.publishSong(ctx, job, origin, job.source, a)
}

func (p *RadioPool) publishSong(ctx context.Context, job radioJob, origin radioOrigin, providerSource string, a catalog.Audio) error {
	if _, err := a.Read(ctx, p.store); err != nil {
		return err
	}
	tx, err := p.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var needed int64
	if storage.IsCatalogKey(a.Key) {
		needed = a.Size
	}
	if err = reserveRadioSpace(ctx, tx, needed); err != nil {
		return err
	}
	var marker int
	err = tx.QueryRowContext(ctx, `UPDATE radio_media m SET origin_id=p.id,provider_source=$4,priority=0,lease=NULL,lease_until=NULL,touched_at=now(),retry_at=NULL
 FROM (SELECT id,provider FROM radio_origins WHERE id=$3 AND enabled AND expires_at=$5 AND expires_at>clock_timestamp() AND rights_ref=$6 FOR SHARE) p
 WHERE m.source_id=$1 AND m.lease=$2 AND m.lease_until>clock_timestamp() AND m.recording_id=$7 AND m.origin_id IS NULL
   AND (p.provider='local' OR EXISTS (SELECT 1 FROM radio_offers o WHERE o.source_id=m.source_id AND o.expires_at>clock_timestamp()
     AND NOT EXISTS(SELECT 1 FROM catalog_source_rejections x WHERE x.recording_id=m.recording_id AND x.user_id=o.user_id AND x.source_id IN ($4,m.source_id))))
 RETURNING 1`, job.source, job.lease, origin.id, providerSource, origin.until, origin.rights, a.RecordingID).Scan(&marker)
	if err != nil {
		return err
	}
	if storage.IsDownloadSourceKey(a.Key) {
		// Serialize with retirement. A new presentation may reuse the same
		// upload only for the recording already bound to it.
		err = tx.QueryRowContext(ctx, `UPDATE song_downloads SET recording_id=$6
 WHERE storage_key=$1 AND source_file_hash=$2 AND file_size_bytes=$3 AND sample_rate=$4 AND frames=$5
   AND upload_id IS NOT NULL AND (recording_id IS NULL OR recording_id=$6) RETURNING 1`,
			a.Key, a.SHA256, a.Size, a.Rate, a.Frames, a.RecordingID).Scan(&marker)
		if errors.Is(err, sql.ErrNoRows) {
			return catalog.ErrInvalid
		}
	} else {
		err = tx.QueryRowContext(ctx, `DELETE FROM radio_retirements WHERE storage_key=$1 AND after_at>now() RETURNING 1`, a.Key).Scan(&marker)
	}
	if err != nil {
		return err
	}
	_, err = tx.ExecContext(ctx, `INSERT INTO catalog_grants(source_id,recording_id,storage_key,source_file_hash,file_size_bytes,sample_rate,frames,can_save,expires_at,rights_ref,ready_at)
 VALUES ($1,$2,$3,$4,$5,$6,$7,true,$8,$9,now())`, a.SourceID, a.RecordingID, a.Key, a.SHA256, a.Size, a.Rate, a.Frames, a.Expires, origin.rights)
	if err != nil {
		return err
	}
	return tx.Commit()
}

// RadioPreparationWait bounds a listener's wait, not the shared worker.
const RadioPreparationWait = 45 * time.Second

// Wait for an existing offer, never create work for a caller-chosen MBID.
// Canceling a skip ends this wait, not the shared preparation.
func (p *RadioPool) Await(ctx context.Context, user uuid.UUID, mbid, id string) error {
	if p == nil {
		return nil
	}
	var successor uuid.NullUUID
	var ready, failed bool
	const status = `SELECT o.successor,m.origin_id IS NOT NULL,COALESCE(m.retry_at>now(),false)
  FROM radio_media m JOIN radio_offers o USING(source_id) WHERE o.user_id=$1 AND m.recording_id=$2 AND m.source_id=$3 AND o.expires_at>now()
  AND ((m.origin_id IS NULL AND EXISTS(SELECT 1 FROM radio_origins WHERE provider<>'local' AND enabled AND expires_at>now()))
    OR EXISTS(SELECT 1 FROM radio_origins p JOIN catalog_grants g ON g.source_id=m.source_id
      WHERE p.id=m.origin_id AND p.enabled AND p.expires_at>now() AND g.ready_at IS NOT NULL AND g.revoked_at IS NULL AND g.expires_at>now()))
  AND NOT EXISTS(SELECT 1 FROM catalog_source_rejections x WHERE x.user_id=$1 AND x.recording_id=$2 AND x.source_id IN (m.source_id,m.provider_source))`
	check := func(q catalogReader) error {
		return q.QueryRowContext(ctx, status, user, mbid, id).Scan(&successor, &ready, &failed)
	}
	// Read the committed successor under the same lock as page admission.
	// Otherwise opposite playback orders can lock the two media rows in reverse.
	tx, err := p.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err = lockRadioAdmission(ctx, tx); err != nil {
		return err
	}
	err = check(tx)
	if errors.Is(err, sql.ErrNoRows) {
		return nil
	} // ordinary catalog intake or an inaccessible offer
	if err != nil {
		return err
	}
	if failed {
		return catalog.ErrNotFound
	}
	_, err = tx.ExecContext(ctx, `UPDATE radio_media SET touched_at=now(),priority=CASE WHEN origin_id IS NOT NULL THEN 0 WHEN source_id=$1 THEN 3 ELSE greatest(priority,2) END
  WHERE source_id IN ($1,$2) AND (retry_at IS NULL OR retry_at<=now()) AND EXISTS(SELECT 1 FROM radio_offers o WHERE o.user_id=$3 AND o.source_id=radio_media.source_id AND o.expires_at>now())`, id, successor, user)
	if err != nil {
		return err
	}
	if err = tx.Commit(); err != nil {
		return err
	}
	p.wake()
	if ready {
		return nil
	}
	ctx, cancel := context.WithTimeout(ctx, RadioPreparationWait)
	defer cancel()
	tick := time.NewTicker(150 * time.Millisecond)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return catalog.ErrUnavailable
		case <-tick.C:
		}
		err = check(p.db)
		if errors.Is(err, sql.ErrNoRows) || failed {
			return catalog.ErrNotFound
		}
		if err != nil || ready {
			return err
		}
	}
}
