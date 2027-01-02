package db

import (
	"context"
	"database/sql"
	"fmt"
	"log"

	_ "github.com/lib/pq"
)

type DB struct {
	*sql.DB

	// TrigramEnabled reports whether the pg_trgm extension is installed on this
	// database. Migrate() populates it as a best-effort step; when false, search
	// stays on the FTS path only. Repositories read this flag to decide whether the
	// similarity() typo-tolerance fallback is available.
	TrigramEnabled bool
}

func New(host, port, user, password, dbname string) (*DB, error) {
	connStr := fmt.Sprintf(
		"host=%s port=%s user=%s password=%s dbname=%s sslmode=disable",
		host, port, user, password, dbname,
	)

	db, err := sql.Open("postgres", connStr)
	if err != nil {
		return nil, fmt.Errorf("failed to open database: %w", err)
	}

	if err := db.Ping(); err != nil {
		return nil, fmt.Errorf("failed to ping database: %w", err)
	}

	return &DB{DB: db}, nil
}

// Keep the schema key compatible with older server processes.
const schemaMigrationLockKey = `hashtextextended('open_music_player_schema_migrate', 0)`

func (db *DB) Migrate() error {
	// Multiple API processes and integration tests can initialize concurrently.
	// A transaction-scoped lock cannot cover the legacy self-contained schema
	// setup below, so hold one session advisory lock for the whole migration.
	conn, err := db.Conn(context.Background())
	if err != nil {
		return fmt.Errorf("acquire migration connection: %w", err)
	}
	defer conn.Close()
	if _, err := conn.ExecContext(context.Background(), `SELECT pg_advisory_lock(`+schemaMigrationLockKey+`)`); err != nil {
		return fmt.Errorf("lock schema migration: %w", err)
	}
	defer func() {
		_, _ = conn.ExecContext(context.Background(), `SELECT pg_advisory_unlock(`+schemaMigrationLockKey+`)`)
	}()

	// Keep startup self-sufficient for local-first dogfood. The SQL files under
	// internal/db/migrations are reference notes for backend-owned schema slices,
	// but a fresh server must be able to create every backend table needed by auth,
	// library, playlists, queue/download, and playback without a separate migration CLI.
	schema := `
	CREATE TABLE IF NOT EXISTS users (
		id UUID PRIMARY KEY,
		email VARCHAR(255) UNIQUE NOT NULL,
		username VARCHAR(50) NOT NULL,
		password_hash VARCHAR(255) NOT NULL,
		created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW()
	);
	CREATE INDEX IF NOT EXISTS idx_users_email ON users(email);

	-- Keep an empty revision after removal so a delayed first import cannot resurrect it.
	CREATE TABLE IF NOT EXISTS taste_profiles (
		user_id UUID PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
		revision UUID NOT NULL,
		songs JSONB CHECK (jsonb_typeof(songs)='array' AND jsonb_array_length(songs) BETWEEN 1 AND 2048 AND octet_length(songs::text) <= 2097152),
		online_artists UUID[]
	);
	-- Existing songs remain the YouTube selection, including after a restart.
	ALTER TABLE taste_profiles ADD COLUMN IF NOT EXISTS spotify_songs JSONB
		CHECK (jsonb_typeof(spotify_songs)='array' AND jsonb_array_length(spotify_songs) BETWEEN 1 AND 2048 AND octet_length(spotify_songs::text) <= 2097152);
	DO $$ BEGIN
		IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='taste_profiles'::regclass AND conname='taste_profiles_online_sources_check') THEN
			ALTER TABLE taste_profiles DROP CONSTRAINT IF EXISTS taste_profiles_check,
				ADD CONSTRAINT taste_profiles_online_sources_check CHECK (
					online_artists IS NULL OR ((songs IS NOT NULL OR spotify_songs IS NOT NULL) AND cardinality(online_artists) BETWEEN 1 AND 3)
				);
		END IF;
	END $$;

	-- Weekly current state has one transactional owner per account. Quota survives
	-- profile resets within this separately retained state. No tap ledger.
	CREATE TABLE IF NOT EXISTS weekly_profiles (
		user_id UUID PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
		state JSONB NOT NULL CHECK (octet_length(state::text) <= 2097152)
	);

	-- Account/source-scoped rolling daily radar admission and last-good metadata.
	-- Redis's allkeys-lru public cache cannot own a durable refresh attempt.
	CREATE TABLE IF NOT EXISTS release_radar_daily (
		user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
		source TEXT NOT NULL CHECK (octet_length(source) BETWEEN 1 AND 160),
		attempted_at TIMESTAMPTZ NOT NULL,
		token UUID NOT NULL,
		phase TEXT NOT NULL CHECK (phase IN ('pending','ready','failed')),
		candidates TEXT CHECK (candidates IS NULL OR octet_length(candidates) <= 262144),
		PRIMARY KEY (user_id,source)
	);

	-- Match the failure to its claim, even if a previous server version later
	-- writes a different token without knowing about this optional column.
	ALTER TABLE release_radar_daily ADD COLUMN IF NOT EXISTS provider_failure_token UUID;

	-- Background radio work is shared by recording, never by account. The
	-- admission row survives restarts, including provider throttling and a
	-- process lost between claiming a recording and publishing its profile.
	CREATE TABLE IF NOT EXISTS radio_enrichment_gate (
		singleton BOOLEAN PRIMARY KEY CHECK (singleton),
		token UUID NOT NULL,
		next_at TIMESTAMPTZ NOT NULL,
		revision BIGINT NOT NULL DEFAULT 0
	);
	CREATE TABLE IF NOT EXISTS radio_enrichment_cache (
		mbid UUID PRIMARY KEY,
		isrcs TEXT[] CHECK (cardinality(isrcs) <= 32 AND octet_length(isrcs::text) <= 512),
		next_attempt TIMESTAMPTZ NOT NULL,
		published_at TIMESTAMPTZ,
		entry TEXT CHECK (octet_length(entry) <= 32768),
		CHECK ((entry IS NULL) = (published_at IS NULL))
	);
	CREATE INDEX IF NOT EXISTS idx_radio_enrichment_recent ON radio_enrichment_cache(published_at DESC, mbid)
		WHERE entry IS NOT NULL;

	CREATE TABLE IF NOT EXISTS jams (
		id UUID PRIMARY KEY,
		owner_user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
		owner_auth_generation BIGINT NOT NULL,
		created_at TIMESTAMPTZ NOT NULL,
		expires_at TIMESTAMPTZ NOT NULL,
		closed_at TIMESTAMPTZ,
		version BIGINT NOT NULL CHECK (version >= 1),
		state JSONB NOT NULL CHECK (octet_length(state::text) <= 65536)
	);
	CREATE INDEX IF NOT EXISTS jams_owner_idx ON jams(owner_user_id);

	CREATE TABLE IF NOT EXISTS refresh_tokens (
		id UUID PRIMARY KEY,
		user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
		token_hash VARCHAR(255) NOT NULL,
		expires_at TIMESTAMP WITH TIME ZONE NOT NULL,
		created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		revoked BOOLEAN DEFAULT FALSE
	);
	CREATE INDEX IF NOT EXISTS idx_refresh_tokens_user_id ON refresh_tokens(user_id);
	CREATE INDEX IF NOT EXISTS idx_refresh_tokens_token_hash ON refresh_tokens(token_hash);

	CREATE TABLE IF NOT EXISTS tracks (
		id BIGSERIAL PRIMARY KEY,
		identity_hash VARCHAR(64) NOT NULL UNIQUE,
		title VARCHAR(500) NOT NULL,
		artist VARCHAR(500),
		album VARCHAR(500),
		duration_ms INTEGER,
		version VARCHAR(100),
		mb_recording_id UUID,
		mb_release_id UUID,
		mb_artist_id UUID,
		mb_verified BOOLEAN NOT NULL DEFAULT FALSE,
		source_url TEXT,
		source_type VARCHAR(50),
		storage_key VARCHAR(500),
		file_size_bytes BIGINT,
		-- Content identity of the bytes stored at storage_key, as "sha256:<hex>".
		-- Empty means "not known yet": tracks downloaded before this column, or
		-- tracks whose hash has not been backfilled by a first separation.
		-- Derived artifacts (track_stems) compare against it to detect replaced
		-- audio, so it must only ever be written by whoever wrote those bytes.
		source_file_hash VARCHAR(128) NOT NULL DEFAULT '',
		codec TEXT,
		bitrate_kbps INTEGER,
		sample_rate_hz INTEGER,
		channels INTEGER,
		content_type TEXT,
		audio_quality_probe_attempted_at TIMESTAMP WITH TIME ZONE,
		metadata_json JSONB,
		metadata_status VARCHAR(50) NOT NULL DEFAULT 'provider',
		metadata_confidence DOUBLE PRECISION,
		metadata_provenance JSONB,
		cover_art_url TEXT,
		metadata_user_edited BOOLEAN NOT NULL DEFAULT FALSE,
		created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW()
	);

	CREATE TABLE IF NOT EXISTS user_library (
		user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
		track_id BIGINT NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
		added_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		catalog_source_id UUID,
		PRIMARY KEY (user_id, track_id)
	);

	-- Install or repair before any conflicting users/tracks DDL: a Library
	-- reader or writer can already hold user_library and still need those tables.
	-- The current trigger needs no table DDL. On upgrade the function's dynamic
	-- SELECT resolves private_owner_id only when fired, after this same schema
	-- transaction has committed both the column and the fence.
	DO $library_fence$
	DECLARE
		library_relation pg_catalog.regclass := 'user_library'::pg_catalog.regclass;
		library_schema name;
		guard_trigger name;
		guard_function name;
	BEGIN
		SELECT n.nspname INTO STRICT library_schema
		FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
		WHERE c.oid = library_relation;

		-- Take this lock only on upgrade, before any conflicting tracks DDL.
		IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_attribute WHERE attrelid=library_relation
			AND attname='catalog_source_id' AND NOT attisdropped) THEN
			-- A finishing writer can hold tracks before adding membership. Never
			-- sit on the Library lock waiting for that writer. A failed NOWAIT
			-- releases both locks at the end of this subtransaction.
			FOR attempt IN 1..100 LOOP
				BEGIN
					EXECUTE pg_catalog.format('LOCK TABLE %1$I.user_library, %1$I.tracks IN ACCESS EXCLUSIVE MODE NOWAIT', library_schema);
					EXIT;
				EXCEPTION WHEN lock_not_available THEN
					IF attempt = 100 THEN RAISE; END IF;
					PERFORM pg_catalog.pg_sleep(0.05);
				END;
			END LOOP;
			EXECUTE pg_catalog.format('ALTER TABLE %I.user_library ADD COLUMN catalog_source_id UUID', library_schema);
		END IF;

		-- Check the final INSERT/UPDATE row for every writer, including upserts.
		-- Resolve the track in the fired table's schema and lock its key to commit.
		EXECUTE pg_catalog.format('CREATE OR REPLACE FUNCTION %I.enforce_user_library_visible_track()', library_schema) || $ddl$
		RETURNS TRIGGER AS $body$
		DECLARE
			visible BOOLEAN;
		BEGIN
			EXECUTE format('SELECT TRUE FROM %I.tracks WHERE id = $1 AND (private_owner_id IS NULL OR private_owner_id = $2) FOR KEY SHARE', TG_TABLE_SCHEMA)
				INTO visible USING NEW.track_id, NEW.user_id;
			IF visible IS DISTINCT FROM TRUE THEN
				RAISE EXCEPTION 'library track not found' USING
					ERRCODE = '23503', TABLE = 'user_library', CONSTRAINT = 'user_library_visible_track';
			END IF;
			RETURN NULL;
		END;
		$body$ LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp
		$ddl$;

		-- A server rollback reinstalls both private-track triggers. Keep catalog
		-- retention independent so the old numeric Add still cannot grant it.
		EXECUTE pg_catalog.format('CREATE OR REPLACE FUNCTION %I.enforce_catalog_membership()', library_schema) || $ddl$
		RETURNS TRIGGER AS $body$
		DECLARE
			visible BOOLEAN := TRUE;
			bound BOOLEAN;
		BEGIN
			EXECUTE format('SELECT source_type IS NOT DISTINCT FROM ''catalog'' FROM %I.tracks
				WHERE id=$1 FOR KEY SHARE', TG_TABLE_SCHEMA) INTO bound USING NEW.track_id;
			-- Only Keep supplies the exact source receipt. Generic numeric rows,
			-- upserts and ownership transfers cannot grant permanent retention.
			-- Existing members retain playback after a grant ends.
			IF TG_OP='UPDATE' AND (NEW.catalog_source_id IS NOT NULL OR OLD.catalog_source_id IS NOT NULL) THEN
				visible := (OLD.user_id, OLD.track_id, OLD.catalog_source_id)
					IS NOT DISTINCT FROM (NEW.user_id, NEW.track_id, NEW.catalog_source_id);
			ELSIF bound AND NEW.catalog_source_id IS NOT NULL THEN
				EXECUTE format('SELECT TRUE FROM %1$I.catalog_grants g
					WHERE g.track_id=$1 AND g.source_id=$2 AND g.ready_at IS NOT NULL AND g.can_save
					AND CASE WHEN EXISTS(SELECT 1 FROM %1$I.radio_media m WHERE m.source_id=g.source_id)
					THEN EXISTS(SELECT 1 FROM %1$I.radio_media m JOIN %1$I.radio_offers o USING(source_id)
						JOIN %1$I.radio_origins p ON p.id=m.origin_id WHERE m.source_id=g.source_id
						AND m.recording_id=g.recording_id AND o.user_id=$3 AND o.expires_at>clock_timestamp()
						AND NOT EXISTS(SELECT 1 FROM %1$I.catalog_source_rejections x WHERE x.user_id=$3
							AND x.recording_id=m.recording_id AND x.source_id=m.provider_source)
						AND p.expires_at>clock_timestamp() AND p.enabled)
					ELSE EXISTS(SELECT 1 FROM %1$I.catalog_entries e WHERE e.kind=''song'' AND e.mbid=g.recording_id) END
					AND g.revoked_at IS NULL AND g.expires_at>clock_timestamp() AND NOT EXISTS
					(SELECT 1 FROM %1$I.catalog_source_rejections x WHERE x.user_id=$3
					AND x.recording_id=g.recording_id AND x.source_id=g.source_id) FOR SHARE OF g', TG_TABLE_SCHEMA)
					INTO visible USING NEW.track_id, NEW.catalog_source_id, NEW.user_id;
			END IF;
			IF visible IS DISTINCT FROM TRUE OR bound IS DISTINCT FROM (NEW.catalog_source_id IS NOT NULL) THEN
				RAISE EXCEPTION 'library track not found' USING
					ERRCODE = '23503', TABLE = 'user_library', CONSTRAINT = 'user_library_visible_track';
			END IF;
			RETURN NULL;
		END;
		$body$ LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp
		$ddl$;

		FOR guard_trigger, guard_function IN VALUES
			('trg_user_library_visible_track', 'enforce_user_library_visible_track'),
			('trg_user_library_catalog', 'enforce_catalog_membership')
		LOOP
			IF NOT EXISTS (
				SELECT 1 FROM pg_catalog.pg_trigger
				WHERE tgrelid = library_relation AND tgname = guard_trigger
					AND tgfoid = pg_catalog.to_regprocedure(pg_catalog.format('%I.%I()', library_schema, guard_function))
					AND tgtype = 21 -- ROW (1) + INSERT (4) + UPDATE (16), neither BEFORE nor INSTEAD OF
					AND tgenabled = 'O' AND NOT tgisinternal AND tgconstraint = 0
					AND tgnargs = 0 AND tgattr = '' AND tgqual IS NULL
					AND tgoldtable IS NULL AND tgnewtable IS NULL
			) THEN
				EXECUTE pg_catalog.format('DROP TRIGGER IF EXISTS %I ON %I.user_library', guard_trigger, library_schema);
				EXECUTE pg_catalog.format('CREATE TRIGGER %I AFTER INSERT OR UPDATE ON %I.user_library
					FOR EACH ROW EXECUTE FUNCTION %I.%I()', guard_trigger, library_schema, library_schema, guard_function);
			END IF;
		END LOOP;
	END $library_fence$;

	ALTER TABLE users ADD COLUMN IF NOT EXISTS connect_auth_generation BIGINT NOT NULL DEFAULT 0;
	CREATE UNIQUE INDEX IF NOT EXISTS idx_tracks_identity_hash ON tracks(identity_hash);
	CREATE INDEX IF NOT EXISTS idx_tracks_mb_recording_id ON tracks(mb_recording_id) WHERE mb_recording_id IS NOT NULL;
	CREATE INDEX IF NOT EXISTS idx_tracks_title ON tracks(title);
	CREATE INDEX IF NOT EXISTS idx_tracks_artist ON tracks(artist);
	CREATE INDEX IF NOT EXISTS idx_tracks_storage_key ON tracks(storage_key) WHERE storage_key IS NOT NULL;
	CREATE INDEX IF NOT EXISTS idx_user_library_user_id ON user_library(user_id);
	CREATE INDEX IF NOT EXISTS idx_user_library_track_id ON user_library(track_id);
	CREATE INDEX IF NOT EXISTS idx_user_library_added_at ON user_library(user_id, added_at DESC);

	CREATE TABLE IF NOT EXISTS playlists (
		id BIGSERIAL PRIMARY KEY,
		user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
		name VARCHAR(255) NOT NULL,
		description TEXT,
		cover_url TEXT,
		is_public BOOLEAN NOT NULL DEFAULT FALSE,
		created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW()
	);
	CREATE INDEX IF NOT EXISTS idx_playlists_user_id ON playlists(user_id);
	CREATE INDEX IF NOT EXISTS idx_playlists_public ON playlists(is_public) WHERE is_public = TRUE;
	CREATE UNIQUE INDEX IF NOT EXISTS idx_playlists_id_user ON playlists(id, user_id);

	CREATE TABLE IF NOT EXISTS playlist_tracks (
		playlist_id BIGINT NOT NULL REFERENCES playlists(id) ON DELETE CASCADE,
		track_id BIGINT NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
		position INTEGER NOT NULL,
		added_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		PRIMARY KEY (playlist_id, track_id)
	);
	CREATE INDEX IF NOT EXISTS idx_playlist_tracks_playlist_id ON playlist_tracks(playlist_id);
	CREATE INDEX IF NOT EXISTS idx_playlist_tracks_track_id ON playlist_tracks(track_id);

	CREATE TABLE IF NOT EXISTS track_favorites (
		user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
		track_id BIGINT NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
		created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		PRIMARY KEY (user_id, track_id)
	);
	CREATE INDEX IF NOT EXISTS idx_track_favorites_user_created ON track_favorites(user_id, created_at DESC);
	CREATE INDEX IF NOT EXISTS idx_track_favorites_track_id ON track_favorites(track_id);

	-- Per-user manual metadata corrections (issue #344). tracks rows are global and
	-- shared across users, so a user edit never mutates tracks.title/artist/album.
	-- A NULL column here means "not overridden"; a row with all three NULL is deleted
	-- rather than stored. These values are DISPLAY-LAYER ONLY: they must never feed the
	-- MusicBrainz matcher, the identity hash, or any ingestion path.
	CREATE TABLE IF NOT EXISTS track_metadata_overrides (
		user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
		track_id BIGINT NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
		title VARCHAR(500),
		artist VARCHAR(500),
		album VARCHAR(500),
		created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		PRIMARY KEY (user_id, track_id),
		CONSTRAINT chk_track_metadata_overrides_not_empty CHECK (
			title IS NOT NULL OR artist IS NOT NULL OR album IS NOT NULL
		)
	);
	-- The catalog song this listener added the track as. It lives here and not on
	-- tracks because one upload is one shared row: a pick there would rename and
	-- re-identify it for every other account. Only this account's own answers may
	-- read it (its Library, CatalogRepository.Owned). Anything that serves another
	-- account or proves a source reads tracks.mb_verified.
	ALTER TABLE track_metadata_overrides ADD COLUMN IF NOT EXISTS recording JSONB;

	-- Track commit precedes Library attachment and job completion. Direct
	-- queue jobs need not have a download_jobs row. This is a replay fence,
	-- not a playback grant or a second job lifecycle.
	CREATE TABLE IF NOT EXISTS download_import_receipts (
		job_id UUID PRIMARY KEY,
		user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
		track_id BIGINT NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
		binding BYTEA NOT NULL CHECK (octet_length(binding) = 32)
	);
	CREATE INDEX IF NOT EXISTS idx_download_import_user ON download_import_receipts(user_id);
	CREATE INDEX IF NOT EXISTS idx_download_import_track ON download_import_receipts(track_id);

	CREATE TABLE IF NOT EXISTS download_jobs (
		id UUID PRIMARY KEY,
		user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
		track_id BIGINT REFERENCES tracks(id) ON DELETE SET NULL,
		url TEXT NOT NULL,
		source_type VARCHAR(50) NOT NULL,
		status VARCHAR(50) NOT NULL DEFAULT 'queued',
		progress INTEGER DEFAULT 0,
		error TEXT,
		retry_count INTEGER NOT NULL DEFAULT 0,
		mb_recording_id UUID,
		candidate_id TEXT,
		source_id TEXT,
		title TEXT,
		artist TEXT,
		album TEXT,
		uploader TEXT,
		duration_ms INTEGER,
		thumbnail_url TEXT,
		metadata_json JSONB,
		created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		started_at TIMESTAMP WITH TIME ZONE,
		completed_at TIMESTAMP WITH TIME ZONE
	);
	CREATE INDEX IF NOT EXISTS idx_download_jobs_user_id ON download_jobs(user_id);
	CREATE INDEX IF NOT EXISTS idx_download_jobs_status ON download_jobs(status);
	CREATE INDEX IF NOT EXISTS idx_download_jobs_user_status ON download_jobs(user_id, status);
	CREATE INDEX IF NOT EXISTS idx_download_jobs_track_id ON download_jobs(track_id) WHERE track_id IS NOT NULL;

	-- A queue enqueue can carry the playlist the user picked for the result. The
	-- target lives on the job, not in the client, so the intent survives both the
	-- user leaving the screen and a server restart mid-download. ON DELETE SET
	-- NULL is the deliberate behavior for a playlist deleted while the download
	-- is still running: the download keeps going, it just has nowhere to land.
	ALTER TABLE download_jobs
		ADD COLUMN IF NOT EXISTS target_playlist_id BIGINT
		REFERENCES playlists(id) ON DELETE SET NULL;
	CREATE INDEX IF NOT EXISTS idx_download_jobs_target_playlist
		ON download_jobs(target_playlist_id) WHERE target_playlist_id IS NOT NULL;

	-- The catalog song a job was asked for, resolved by the server so it survives
	-- a retry and a restart. metadata_json cannot hold it: the queue route fills
	-- that column from the client's request, so a client could forge one.
	ALTER TABLE download_jobs ADD COLUMN IF NOT EXISTS recording JSONB;

	CREATE TABLE IF NOT EXISTS source_selection_sessions (
		id UUID PRIMARY KEY,
		user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
		query TEXT NOT NULL,
		context TEXT NOT NULL DEFAULT '',
		candidates JSONB NOT NULL,
		recommended_candidate_id TEXT,
		created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		expires_at TIMESTAMP WITH TIME ZONE NOT NULL,
		CONSTRAINT chk_source_selection_sessions_candidates CHECK (
			jsonb_typeof(candidates) = 'array'
			AND jsonb_array_length(candidates) BETWEEN 1 AND 50
			AND octet_length(candidates::text) <= 49152
		),
		CONSTRAINT chk_source_selection_sessions_recommended_candidate_id CHECK (
			recommended_candidate_id IS NULL
			OR char_length(BTRIM(recommended_candidate_id)) BETWEEN 1 AND 256
		),
		CONSTRAINT chk_source_selection_sessions_expiry CHECK (expires_at > created_at),
		CONSTRAINT uq_source_selection_sessions_id_user UNIQUE (id, user_id)
	);
	CREATE INDEX IF NOT EXISTS idx_source_selection_sessions_user_expires
		ON source_selection_sessions(user_id, expires_at DESC);
	CREATE INDEX IF NOT EXISTS idx_source_selection_sessions_expires
		ON source_selection_sessions(expires_at);

	CREATE TABLE IF NOT EXISTS source_selection_decisions (
		id UUID PRIMARY KEY,
		session_id UUID,
		session_owner_id UUID,
		user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
		selected_candidate_id TEXT NOT NULL,
		recommended_candidate_id TEXT,
		action VARCHAR(16) NOT NULL,
		origin VARCHAR(32) NOT NULL,
		reason TEXT,
		selected_candidate JSONB NOT NULL,
		source_quality JSONB NOT NULL DEFAULT '{}'::jsonb,
		download_job_id UUID REFERENCES download_jobs(id) ON DELETE SET NULL,
		track_id BIGINT REFERENCES tracks(id) ON DELETE SET NULL,
		research_review_id UUID,
		created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		CONSTRAINT chk_source_selection_decisions_selected_candidate_id CHECK (
			char_length(BTRIM(selected_candidate_id)) BETWEEN 1 AND 256
		),
		CONSTRAINT chk_source_selection_decisions_recommended_candidate_id CHECK (
			recommended_candidate_id IS NULL
			OR char_length(BTRIM(recommended_candidate_id)) BETWEEN 1 AND 256
		),
		CONSTRAINT chk_source_selection_decisions_action CHECK (action IN ('selected', 'accepted', 'overridden')),
		CONSTRAINT chk_source_selection_decisions_action_matches_recommendation CHECK (
			(recommended_candidate_id IS NULL AND action = 'selected')
			OR (recommended_candidate_id IS NOT NULL AND (
				(action = 'accepted' AND selected_candidate_id = recommended_candidate_id)
				OR (action = 'overridden' AND selected_candidate_id <> recommended_candidate_id)
			))
		),
		CONSTRAINT chk_source_selection_decisions_origin CHECK (origin IN ('discovery', 'direct_url', 'playlist_explicit', 'research')),
		CONSTRAINT chk_source_selection_decisions_reason CHECK (reason IS NULL OR char_length(BTRIM(reason)) BETWEEN 1 AND 2000),
		CONSTRAINT chk_source_selection_decisions_candidate CHECK (
			jsonb_typeof(selected_candidate) = 'object'
			AND selected_candidate ->> 'candidateId' = selected_candidate_id
			AND octet_length(selected_candidate::text) <= 49152
		),
		CONSTRAINT chk_source_selection_decisions_source_quality CHECK (jsonb_typeof(source_quality) = 'object'),
		CONSTRAINT chk_source_selection_decisions_session_reference CHECK (
			(session_id IS NULL) = (session_owner_id IS NULL)
		),
		CONSTRAINT chk_source_selection_decisions_session_owner_matches_user CHECK (
			session_id IS NULL OR session_owner_id = user_id
		),
		CONSTRAINT chk_source_selection_decisions_research_review CHECK (
			(origin = 'research' AND session_id IS NULL AND research_review_id IS NOT NULL)
			OR (origin <> 'research' AND research_review_id IS NULL)
		),
		CONSTRAINT fk_source_selection_decisions_session_owner
			FOREIGN KEY (session_id, session_owner_id)
			REFERENCES source_selection_sessions (id, user_id)
			ON DELETE SET NULL (session_id, session_owner_id)
	);
	CREATE INDEX IF NOT EXISTS idx_source_selection_decisions_user_created
		ON source_selection_decisions(user_id, created_at DESC);
	CREATE UNIQUE INDEX IF NOT EXISTS idx_source_selection_decisions_one_per_session
		ON source_selection_decisions(session_id) WHERE session_id IS NOT NULL;
	CREATE INDEX IF NOT EXISTS idx_source_selection_decisions_download_job_id
		ON source_selection_decisions(download_job_id) WHERE download_job_id IS NOT NULL;
	CREATE INDEX IF NOT EXISTS idx_source_selection_decisions_track_id
		ON source_selection_decisions(track_id) WHERE track_id IS NOT NULL;

	CREATE TABLE IF NOT EXISTS source_selection_queue_intents (
		decision_id UUID PRIMARY KEY REFERENCES source_selection_decisions(id) ON DELETE CASCADE,
		user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
		download_job_id UUID NOT NULL UNIQUE REFERENCES download_jobs(id) ON DELETE CASCADE,
		queue_item_id TEXT NOT NULL UNIQUE,
		insert_position TEXT NOT NULL DEFAULT 'last',
		created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		CONSTRAINT chk_source_selection_queue_intents_item_id CHECK (
			char_length(BTRIM(queue_item_id)) BETWEEN 1 AND 128
		),
		CONSTRAINT chk_source_selection_queue_intents_position CHECK (
			char_length(BTRIM(insert_position)) BETWEEN 1 AND 32
		)
	);
	CREATE INDEX IF NOT EXISTS idx_source_selection_queue_intents_user_job
		ON source_selection_queue_intents(user_id, download_job_id);

	CREATE TABLE IF NOT EXISTS track_sources (
		id BIGSERIAL PRIMARY KEY,
		track_id BIGINT NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
		provider VARCHAR(50) NOT NULL,
		source_id TEXT NOT NULL DEFAULT '',
		source_url TEXT NOT NULL DEFAULT '',
		created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW()
	);
	CREATE UNIQUE INDEX IF NOT EXISTS idx_track_sources_provider_source_id ON track_sources(provider, source_id) WHERE source_id <> '';
	CREATE INDEX IF NOT EXISTS idx_track_sources_provider_source_url ON track_sources(provider, source_url) WHERE source_url <> '';
	CREATE INDEX IF NOT EXISTS idx_track_sources_track_id ON track_sources(track_id);

	CREATE TABLE IF NOT EXISTS playlist_import_jobs (
		id UUID PRIMARY KEY,
		user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
		playlist_id BIGINT NOT NULL REFERENCES playlists(id) ON DELETE CASCADE,
		source_url TEXT NOT NULL,
		source_title TEXT,
		status VARCHAR(32) NOT NULL DEFAULT 'resolving',
		total_items INTEGER NOT NULL DEFAULT 0,
		imported_items INTEGER NOT NULL DEFAULT 0,
		queued_items INTEGER NOT NULL DEFAULT 0,
		failed_items INTEGER NOT NULL DEFAULT 0,
		skipped_items INTEGER NOT NULL DEFAULT 0,
		max_items INTEGER NOT NULL DEFAULT 500,
		error TEXT,
		created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW()
	);
	CREATE INDEX IF NOT EXISTS idx_playlist_import_jobs_user_updated ON playlist_import_jobs(user_id, updated_at DESC);
	CREATE INDEX IF NOT EXISTS idx_playlist_import_jobs_playlist_id ON playlist_import_jobs(playlist_id);

	CREATE TABLE IF NOT EXISTS playlist_import_items (
		id BIGSERIAL PRIMARY KEY,
		import_job_id UUID NOT NULL REFERENCES playlist_import_jobs(id) ON DELETE CASCADE,
		source_index INTEGER NOT NULL,
		playlist_position INTEGER NOT NULL,
		source_id TEXT NOT NULL DEFAULT '',
		source_url TEXT NOT NULL DEFAULT '',
		title TEXT NOT NULL DEFAULT '',
		artist TEXT NOT NULL DEFAULT '',
		album TEXT NOT NULL DEFAULT '',
		uploader TEXT NOT NULL DEFAULT '',
		duration_ms INTEGER NOT NULL DEFAULT 0,
		thumbnail_url TEXT NOT NULL DEFAULT '',
		status VARCHAR(32) NOT NULL DEFAULT 'pending',
		error TEXT,
		track_id BIGINT REFERENCES tracks(id) ON DELETE SET NULL,
		download_job_id TEXT,
		created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		UNIQUE (import_job_id, source_index)
	);
	CREATE INDEX IF NOT EXISTS idx_playlist_import_items_job_source ON playlist_import_items(import_job_id, source_index);
	CREATE INDEX IF NOT EXISTS idx_playlist_import_items_download_job_id ON playlist_import_items(download_job_id) WHERE download_job_id IS NOT NULL;
	CREATE INDEX IF NOT EXISTS idx_playlist_import_items_status ON playlist_import_items(status);

	CREATE TABLE IF NOT EXISTS playlist_source_bindings (
		id BIGSERIAL PRIMARY KEY,
		playlist_id BIGINT NOT NULL UNIQUE,
		user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
		provider VARCHAR(50) NOT NULL,
		provider_playlist_id TEXT NOT NULL,
		canonical_url TEXT NOT NULL,
		sync_enabled BOOLEAN NOT NULL DEFAULT FALSE,
		last_sync_status VARCHAR(32),
		last_sync_started_at TIMESTAMP WITH TIME ZONE,
		last_sync_completed_at TIMESTAMP WITH TIME ZONE,
		last_sync_error_redacted TEXT,
		snapshot_fingerprint VARCHAR(512),
		snapshot_generation BIGINT NOT NULL DEFAULT 0,
		created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		CONSTRAINT chk_playlist_source_bindings_identity CHECK (
			char_length(BTRIM(provider)) BETWEEN 1 AND 50
			AND char_length(BTRIM(provider_playlist_id)) BETWEEN 1 AND 1024
			AND char_length(BTRIM(canonical_url)) BETWEEN 1 AND 8192
		),
		CONSTRAINT chk_playlist_source_bindings_generation CHECK (snapshot_generation >= 0),
		CONSTRAINT fk_playlist_source_bindings_playlist_owner
			FOREIGN KEY (playlist_id, user_id)
			REFERENCES playlists (id, user_id)
			ON DELETE CASCADE,
		CONSTRAINT uq_playlist_source_bindings_user_provider_playlist
			UNIQUE (user_id, provider, provider_playlist_id)
	);
	CREATE INDEX IF NOT EXISTS idx_playlist_source_bindings_provider_source
		ON playlist_source_bindings(provider, provider_playlist_id);
	CREATE INDEX IF NOT EXISTS idx_playlist_source_bindings_sync_enabled
		ON playlist_source_bindings(sync_enabled) WHERE sync_enabled = TRUE;

	CREATE TABLE IF NOT EXISTS playlist_source_entries (
		id BIGSERIAL PRIMARY KEY,
		source_binding_id BIGINT NOT NULL REFERENCES playlist_source_bindings(id) ON DELETE CASCADE,
		provider_entry_id TEXT NOT NULL,
		source_url TEXT NOT NULL DEFAULT '',
		track_id BIGINT REFERENCES tracks(id) ON DELETE SET NULL,
		source_order INTEGER NOT NULL,
		created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		CONSTRAINT chk_playlist_source_entries_provider_entry_id CHECK (
			char_length(BTRIM(provider_entry_id)) BETWEEN 1 AND 1024
		),
		CONSTRAINT chk_playlist_source_entries_source_order CHECK (source_order >= 0),
		UNIQUE (source_binding_id, provider_entry_id)
	);
	CREATE INDEX IF NOT EXISTS idx_playlist_source_entries_track_id
		ON playlist_source_entries(track_id) WHERE track_id IS NOT NULL;
	CREATE INDEX IF NOT EXISTS idx_playlist_source_entries_binding_order
		ON playlist_source_entries(source_binding_id, source_order);

	ALTER TABLE playlist_import_items
		ADD COLUMN IF NOT EXISTS playlist_source_entry_id BIGINT
		REFERENCES playlist_source_entries(id) ON DELETE SET NULL;
	CREATE INDEX IF NOT EXISTS idx_playlist_import_items_source_entry
		ON playlist_import_items(playlist_source_entry_id) WHERE playlist_source_entry_id IS NOT NULL;

	-- Source-bound tombstone survives source entry retirement; NULL alone means legacy.
	ALTER TABLE playlist_import_items ADD COLUMN IF NOT EXISTS source_bound BOOLEAN NOT NULL DEFAULT FALSE;
	UPDATE playlist_import_items SET source_bound = TRUE WHERE playlist_source_entry_id IS NOT NULL AND NOT source_bound;
	ALTER TABLE playlist_import_items ADD COLUMN IF NOT EXISTS selection_decision_id UUID REFERENCES source_selection_decisions(id) ON DELETE SET NULL;
	ALTER TABLE playlist_import_jobs ADD COLUMN IF NOT EXISTS sync_binding_id BIGINT REFERENCES playlist_source_bindings(id) ON DELETE SET NULL;
	ALTER TABLE playlist_import_jobs ADD COLUMN IF NOT EXISTS is_source_sync BOOLEAN NOT NULL DEFAULT FALSE;
	ALTER TABLE playlist_import_jobs ADD COLUMN IF NOT EXISTS sync_generation BIGINT NOT NULL DEFAULT 0;
	ALTER TABLE playlist_import_jobs ADD COLUMN IF NOT EXISTS sync_request_binding_id BIGINT NOT NULL DEFAULT 0;
	ALTER TABLE playlist_import_jobs ADD COLUMN IF NOT EXISTS sync_accepted BOOLEAN NOT NULL DEFAULT FALSE;
	ALTER TABLE playlist_import_jobs ADD COLUMN IF NOT EXISTS sync_added INTEGER NOT NULL DEFAULT 0;
	ALTER TABLE playlist_import_jobs ADD COLUMN IF NOT EXISTS sync_removed INTEGER NOT NULL DEFAULT 0;
	ALTER TABLE playlist_import_jobs ADD COLUMN IF NOT EXISTS sync_reordered BOOLEAN NOT NULL DEFAULT FALSE;
	CREATE UNIQUE INDEX IF NOT EXISTS idx_playlist_one_active_source_sync ON playlist_import_jobs(playlist_id)
		WHERE is_source_sync AND status IN ('resolving', 'importing');


	ALTER TABLE tracks ADD COLUMN IF NOT EXISTS source_url TEXT;
	ALTER TABLE tracks ADD COLUMN IF NOT EXISTS source_type VARCHAR(50);
	ALTER TABLE tracks ADD COLUMN IF NOT EXISTS storage_key VARCHAR(500);
	ALTER TABLE tracks ADD COLUMN IF NOT EXISTS file_size_bytes BIGINT;
	ALTER TABLE tracks ADD COLUMN IF NOT EXISTS source_file_hash VARCHAR(128) NOT NULL DEFAULT '';
	ALTER TABLE tracks ADD COLUMN IF NOT EXISTS codec TEXT;
	ALTER TABLE tracks ADD COLUMN IF NOT EXISTS bitrate_kbps INTEGER;
	ALTER TABLE tracks ADD COLUMN IF NOT EXISTS sample_rate_hz INTEGER;
	ALTER TABLE tracks ADD COLUMN IF NOT EXISTS channels INTEGER;
	ALTER TABLE tracks ADD COLUMN IF NOT EXISTS content_type TEXT;
	ALTER TABLE tracks ADD COLUMN IF NOT EXISTS audio_quality_probe_attempted_at TIMESTAMP WITH TIME ZONE;
	ALTER TABLE tracks ADD COLUMN IF NOT EXISTS metadata_json JSONB;
	ALTER TABLE tracks ADD COLUMN IF NOT EXISTS metadata_status VARCHAR(50) NOT NULL DEFAULT 'provider';
	ALTER TABLE tracks ADD COLUMN IF NOT EXISTS metadata_confidence DOUBLE PRECISION;
	ALTER TABLE tracks ADD COLUMN IF NOT EXISTS metadata_provenance JSONB;
	ALTER TABLE tracks ADD COLUMN IF NOT EXISTS cover_art_url TEXT;
	ALTER TABLE tracks ADD COLUMN IF NOT EXISTS metadata_user_edited BOOLEAN NOT NULL DEFAULT FALSE;
	ALTER TABLE tracks ADD COLUMN IF NOT EXISTS genre VARCHAR(200);

	CREATE INDEX IF NOT EXISTS idx_tracks_genre ON tracks(genre);

	-- Existing tracks stay shared. No external import admission is registered.
	-- Block account deletion until an explicit private object retirement workflow
	-- exists: cascading here would leave original bytes without their custodian.
	ALTER TABLE tracks ADD COLUMN IF NOT EXISTS private_owner_id UUID REFERENCES users(id) ON DELETE RESTRICT;
	-- Audition uses byte-exact URL equality. A hash index avoids btree tuple
	-- limits on legacy, unbounded TEXT URLs and PostgreSQL rechecks equality.
	CREATE INDEX IF NOT EXISTS idx_tracks_audition_source
		ON tracks USING hash (source_url COLLATE "C")
		WHERE private_owner_id IS NULL AND source_url IS NOT NULL
			AND file_size_bytes > 0 AND btrim(storage_key) <> '';
	DO $$ BEGIN
		IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'tracks'::regclass AND conname = 'tracks_private_exact_source') THEN
			ALTER TABLE tracks ADD CONSTRAINT tracks_private_exact_source CHECK (
				private_owner_id IS NULL OR (
					private_owner_id <> '00000000-0000-0000-0000-000000000000'::uuid
					AND source_file_hash IS NOT NULL AND octet_length(source_file_hash) = 71
					AND source_file_hash COLLATE "C" ~ '^sha256:[0-9a-f]{64}$'
					AND file_size_bytes IS NOT NULL AND file_size_bytes > 0
					AND storage_key IS NOT NULL AND storage_key <> ''
				)
			);
		END IF;
	END $$;
	CREATE UNIQUE INDEX IF NOT EXISTS idx_tracks_private_exact_source
		ON tracks(private_owner_id, source_file_hash, file_size_bytes) WHERE private_owner_id IS NOT NULL;

	-- Scope is chosen only on INSERT; in particular a shared row with existing
	-- memberships cannot be claimed by converting it to a private row. A private
	-- track's identity and original byte handle never change in place.
	CREATE OR REPLACE FUNCTION enforce_tracks_private_custody() RETURNS TRIGGER AS $$
	BEGIN
		IF NEW.private_owner_id IS DISTINCT FROM OLD.private_owner_id OR (
			OLD.private_owner_id IS NOT NULL AND
			(NEW.id, NEW.identity_hash, NEW.storage_key, NEW.source_file_hash, NEW.file_size_bytes, NEW.duration_ms)
			IS DISTINCT FROM
			(OLD.id, OLD.identity_hash, OLD.storage_key, OLD.source_file_hash, OLD.file_size_bytes, OLD.duration_ms)
		) THEN
			RAISE EXCEPTION 'private track custody cannot change' USING
				ERRCODE = '23514', CONSTRAINT = 'tracks_private_custody';
		END IF;
		RETURN NULL;
	END;
	$$ LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp;
	DROP TRIGGER IF EXISTS trg_tracks_private_custody ON tracks;
	CREATE TRIGGER trg_tracks_private_custody AFTER UPDATE ON tracks FOR EACH ROW
		WHEN (OLD.private_owner_id IS NOT NULL OR NEW.private_owner_id IS NOT NULL)
		EXECUTE FUNCTION enforce_tracks_private_custody();

	CREATE OR REPLACE FUNCTION enforce_tracks_catalog_custody() RETURNS TRIGGER AS $$
	BEGIN
		-- A retained catalog copy remains the same reviewed edition for all
		-- listeners. Account-specific overrides live outside this row.
		IF (OLD.id, OLD.source_type, OLD.source_url, OLD.identity_hash, OLD.storage_key, OLD.source_file_hash,
			 OLD.file_size_bytes, OLD.duration_ms, OLD.mb_recording_id, OLD.mb_release_id, OLD.mb_artist_id,
			 OLD.mb_verified, OLD.title, OLD.artist, OLD.album, OLD.version, OLD.sample_rate_hz, OLD.codec, OLD.channels)
			IS DISTINCT FROM
			(NEW.id, NEW.source_type, NEW.source_url, NEW.identity_hash, NEW.storage_key, NEW.source_file_hash,
			 NEW.file_size_bytes, NEW.duration_ms, NEW.mb_recording_id, NEW.mb_release_id, NEW.mb_artist_id,
			 NEW.mb_verified, NEW.title, NEW.artist, NEW.album, NEW.version, NEW.sample_rate_hz, NEW.codec, NEW.channels)
		THEN
			RAISE EXCEPTION 'reviewed catalog copy cannot change' USING
				ERRCODE = '23514', CONSTRAINT = 'tracks_catalog_custody';
		END IF;
		RETURN NULL;
	END;
	$$ LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp;
	DROP TRIGGER IF EXISTS trg_tracks_catalog_custody ON tracks;
	CREATE TRIGGER trg_tracks_catalog_custody AFTER UPDATE ON tracks FOR EACH ROW
		WHEN (OLD.source_type='catalog' OR NEW.source_type='catalog')
		EXECUTE FUNCTION enforce_tracks_catalog_custody();

	-- Retain committed operations independently of current Library membership.
	CREATE UNIQUE INDEX IF NOT EXISTS idx_tracks_private_receipt_custody ON tracks(private_owner_id, id);
	CREATE TABLE IF NOT EXISTS private_import_receipts (
		owner_id UUID NOT NULL,
		operation_id UUID NOT NULL CHECK (operation_id <> '00000000-0000-0000-0000-000000000000'::uuid),
		track_id BIGINT NOT NULL,
		intent_hash CHAR(64) NOT NULL CHECK (intent_hash COLLATE "C" ~ '^[0-9a-f]{64}$'),
		committed_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
		PRIMARY KEY (owner_id, operation_id),
		FOREIGN KEY (owner_id, track_id) REFERENCES tracks(private_owner_id, id) ON DELETE RESTRICT
	);
	CREATE INDEX IF NOT EXISTS idx_private_import_receipts_track ON private_import_receipts(track_id);

	-- One never-reused attempt and one intent fingerprint per operation. Keep
	-- exact custody even if the account disappears; do not cascade orphan keys.
	CREATE TABLE IF NOT EXISTS private_import_attempts (
		owner_id UUID NOT NULL,
		operation_id UUID NOT NULL,
		attempt_id UUID NOT NULL UNIQUE,
		intent_hash CHAR(64) NOT NULL CHECK (intent_hash COLLATE "C" ~ '^[0-9a-f]{64}$'),
		sha256 VARCHAR(71) NOT NULL CHECK (sha256 COLLATE "C" ~ '^sha256:[0-9a-f]{64}$'),
		byte_length BIGINT NOT NULL CHECK (byte_length BETWEEN 1 AND 67108864),
		duration_ms INTEGER CHECK (duration_ms BETWEEN 1 AND 1800000),
		title TEXT NOT NULL,
		artist TEXT NOT NULL,
		album TEXT NOT NULL,
		phase TEXT NOT NULL CHECK (phase IN ('reserved','putting','observed','stored','winner','refused','retiring','quarantined','cleaned')),
		expires_at TIMESTAMPTZ NOT NULL,
		cleanup_after TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
		PRIMARY KEY (owner_id, operation_id),
		CHECK (phase IN ('reserved','refused') OR duration_ms IS NOT NULL)
	);
	CREATE INDEX IF NOT EXISTS idx_private_import_attempts_expiry ON private_import_attempts(expires_at)
		WHERE phase IN ('reserved','putting','observed','stored');
	CREATE INDEX IF NOT EXISTS idx_private_import_attempts_cleanup ON private_import_attempts(cleanup_after)
		WHERE phase = 'retiring';
	CREATE INDEX IF NOT EXISTS idx_private_import_attempts_active ON private_import_attempts(owner_id)
		WHERE phase IN ('reserved','putting','observed','stored','retiring','quarantined');

	CREATE TABLE IF NOT EXISTS mix_plans (
		id UUID PRIMARY KEY,
		user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
		schema_version INTEGER NOT NULL DEFAULT 1,
		name VARCHAR(255) NOT NULL,
		payload JSONB NOT NULL,
		summary JSONB NOT NULL DEFAULT '{}'::jsonb,
		version INTEGER NOT NULL DEFAULT 1,
		created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		CONSTRAINT chk_mix_plans_schema_version CHECK (schema_version >= 1),
		CONSTRAINT chk_mix_plans_version CHECK (version >= 1)
	);

	CREATE INDEX IF NOT EXISTS idx_mix_plans_user_updated ON mix_plans(user_id, updated_at DESC);

	-- FROZEN PROJECTION INTERFACE (omp_* functions)
	--
	-- Every omp_* function below is a FROZEN interface. track_analysis.effective_bpm
	-- and track_analysis.effective_camelot are GENERATED ALWAYS ... STORED over these
	-- functions, and PostgreSQL does NOT recompute already-stored values when a
	-- function body is replaced. Because this block runs CREATE OR REPLACE on every
	-- boot, an in-place semantic edit silently leaves every deployed row on the OLD
	-- projection while only newly written rows use the new one -- and the partial
	-- indexes idx_track_analysis_effective_bpm / idx_track_analysis_effective_camelot_bpm
	-- keep serving those stale values to the nearby/harmonic queries.
	--
	-- Measured on PostgreSQL 15.18 after replacing such a function: VACUUM FULL, a
	-- table-rewriting ALTER TABLE ... ALTER COLUMN TYPE, and an UPDATE that touches
	-- only a non-base column all leave the stored value stale. ONLY these refresh it:
	--   * UPDATE track_analysis SET summary_json = summary_json (assign a BASE column);
	--   * ALTER TABLE track_analysis DROP COLUMN <generated>, then ADD COLUMN
	--     <generated> ... GENERATED ALWAYS AS (...) STORED.
	--
	-- Upgrade path for a SEMANTIC change -- never edit a body in place:
	--   1. Add a NEW versioned function (e.g. omp_effective_analysis_bpm_v2) and leave
	--      the frozen one untouched.
	--   2. In the same release, drop and re-add the generated column against the new
	--      function (or batch-rewrite every row through its base columns) and rebuild
	--      the dependent partial indexes.
	--   3. Keep the old function until no column or index references it.
	-- Only edits that provably cannot change output (comments, whitespace, and
	-- schema-qualifying a call that already resolved to the same public function)
	-- are allowed in place.
	--
	-- RESTORABILITY: every call one omp_* function makes to another MUST be
	-- schema-qualified (public.omp_...). pg_dump emits the whole archive under
	-- an explicit set_config('search_path', '', false), and pg_restore INLINES
	-- these IMMUTABLE SQL bodies while building track_analysis's GENERATED
	-- ALWAYS columns. An unqualified inner call is unresolvable there, so
	-- CREATE TABLE public.track_analysis fails and the restore silently lands a
	-- database with no track_analysis at all -- which the next Migrate() then
	-- recreates EMPTY. TestSchemaFunctionsResolveWithoutSearchPath reproduces
	-- exactly that resolution and fails if a call loses its schema.
	--
	-- Backpressure: checkGeneratedProjectionDrift (bottom of this file) compares a
	-- bounded sample of stored values against a fresh evaluation on every Migrate()
	-- and logs loudly on mismatch. generatedProjectionProbes must list every generated
	-- projection column; TestGeneratedProjectionProbeCoversEveryGeneratedColumn fails
	-- if a new one is added without registering it.
	--
	-- Filter projections are generated from the same compact fields served by the
	-- analysis list boundary. The helper functions distinguish absent/invalid
	-- override facts from valid values, so a malformed manual edit cannot hide a
	-- valid analyzer result. manual_timing_v2.bpm is the canonical timing edit
	-- and therefore wins before the ordinary compact BPM field.
	CREATE OR REPLACE FUNCTION omp_compact_number_value(document JSONB, field TEXT)
	RETURNS DOUBLE PRECISION
	LANGUAGE SQL
	IMMUTABLE
	PARALLEL SAFE
	AS $$
		SELECT CASE
			WHEN jsonb_typeof(document -> field) = 'number' THEN
				CASE WHEN (document ->> field)::numeric BETWEEN -1.7976931348623157e308::numeric AND 1.7976931348623157e308::numeric
					THEN (document ->> field)::DOUBLE PRECISION END
			WHEN jsonb_typeof(document -> field) = 'object'
				AND jsonb_typeof(document -> field -> 'value') = 'number' THEN
				CASE WHEN (document -> field ->> 'value')::numeric BETWEEN -1.7976931348623157e308::numeric AND 1.7976931348623157e308::numeric
					THEN (document -> field ->> 'value')::DOUBLE PRECISION END
			WHEN jsonb_typeof(document -> field) = 'object'
				AND NOT ((document -> field) ? 'value')
				AND jsonb_typeof(document -> field -> 'nativeBpm') = 'number' THEN
				CASE WHEN (document -> field ->> 'nativeBpm')::numeric BETWEEN -1.7976931348623157e308::numeric AND 1.7976931348623157e308::numeric
					THEN (document -> field ->> 'nativeBpm')::DOUBLE PRECISION END
		END
	$$;

	CREATE OR REPLACE FUNCTION omp_compact_camelot_value(document JSONB)
	RETURNS TEXT
	LANGUAGE SQL
	IMMUTABLE
	PARALLEL SAFE
	AS $$
		SELECT CASE
			WHEN jsonb_typeof(document -> 'camelot') = 'string'
				AND char_length(BTRIM(document ->> 'camelot')) BETWEEN 1 AND 128
				THEN UPPER(BTRIM(document ->> 'camelot'))
			WHEN jsonb_typeof(document -> 'camelot') = 'object'
				AND jsonb_typeof(document -> 'camelot' -> 'value') = 'string'
				AND char_length(BTRIM(document -> 'camelot' ->> 'value')) BETWEEN 1 AND 128
				THEN UPPER(BTRIM(document -> 'camelot' ->> 'value'))
		END
	$$;

	CREATE OR REPLACE FUNCTION omp_manual_timing_bpm(document JSONB)
	RETURNS DOUBLE PRECISION
	LANGUAGE SQL
	IMMUTABLE
	PARALLEL SAFE
	AS $$
		-- This mirrors decodeCompactManualTimingOverride and validCompactManualTiming:
		-- malformed optional scalar values decode as absent; structurally valid v2
		-- timing wins over its legacy form; timing with an invalid grid is ignored.
		WITH timing AS (
			SELECT document -> 'manual_timing_v2' AS value, TRUE AS requires_schema
			UNION ALL
			SELECT document -> 'manual_timing_override' AS value, FALSE AS requires_schema
		), valid AS (
			SELECT value
			FROM timing
			WHERE jsonb_typeof(value) = 'object'
				AND NOT EXISTS (
					SELECT 1
					FROM jsonb_object_keys(value) AS key
					WHERE key NOT IN (
						'schema_version', 'bpm', 'beat_anchor_ms', 'beats_per_bar',
						'downbeat_phase_index', 'phrase_length_bars', 'confidence',
						'provenance', 'revision', 'updated_at'
					)
				)
				AND (
					(requires_schema
						AND jsonb_typeof(value -> 'schema_version') = 'number'
						AND value ->> 'schema_version' = '2')
					OR (NOT requires_schema AND (
						NOT (value ? 'schema_version')
						OR (jsonb_typeof(value -> 'schema_version') = 'number' AND value ->> 'schema_version' = '2')
					))
				)
				-- A finite decoded BPM outside the manual 30..300 range invalidates the
				-- timing document. An unparseable value is absent, matching Go decoding.
				AND (
					jsonb_typeof(value -> 'bpm') IS DISTINCT FROM 'number'
					OR (value ->> 'bpm')::numeric NOT BETWEEN -1.7976931348623157e308::numeric AND 1.7976931348623157e308::numeric
					OR (value ->> 'bpm')::numeric BETWEEN 30 AND 300
				)
				-- A finite integer anchor below zero invalidates the timing document.
				AND (
					jsonb_typeof(value -> 'beat_anchor_ms') IS DISTINCT FROM 'number'
					OR (value ->> 'beat_anchor_ms')::numeric <> trunc((value ->> 'beat_anchor_ms')::numeric)
					OR (value ->> 'beat_anchor_ms')::numeric NOT BETWEEN -9223372036854775808 AND 9223372036854775807
					OR (value ->> 'beat_anchor_ms')::numeric >= 0
				)
				-- A finite positive meter above 32 beats is rejected by the compact
				-- timing validator. Invalid/non-integer meter values decode as absent.
				AND (
					jsonb_typeof(value -> 'beats_per_bar') IS DISTINCT FROM 'number'
					OR (value ->> 'beats_per_bar')::numeric <> trunc((value ->> 'beats_per_bar')::numeric)
					OR (value ->> 'beats_per_bar')::numeric NOT BETWEEN -9223372036854775808 AND 9223372036854775807
					OR (value ->> 'beats_per_bar')::numeric <= 0
					OR (value ->> 'beats_per_bar')::numeric <= 32
				)
				-- Positive phrases over 128 bars are explicitly rejected by the compact
				-- validator. Non-integer/out-of-range values decode as absent instead.
				AND (
					jsonb_typeof(value -> 'phrase_length_bars') IS DISTINCT FROM 'number'
					OR (value ->> 'phrase_length_bars')::numeric <> trunc((value ->> 'phrase_length_bars')::numeric)
					OR (value ->> 'phrase_length_bars')::numeric NOT BETWEEN -9223372036854775808 AND 9223372036854775807
					OR (value ->> 'phrase_length_bars')::numeric <= 0
					OR (value ->> 'phrase_length_bars')::numeric <= 128
				)
				-- A decoded phase needs a decoded 1..32 meter and must lie in that
				-- meter. Invalid/non-integer phase values themselves decode as absent.
				AND (
					jsonb_typeof(value -> 'downbeat_phase_index') IS DISTINCT FROM 'number'
					OR (value ->> 'downbeat_phase_index')::numeric <> trunc((value ->> 'downbeat_phase_index')::numeric)
					OR (value ->> 'downbeat_phase_index')::numeric NOT BETWEEN 0 AND 9223372036854775807
					OR (
						jsonb_typeof(value -> 'beats_per_bar') = 'number'
						AND (value ->> 'beats_per_bar')::numeric = trunc((value ->> 'beats_per_bar')::numeric)
						AND (value ->> 'beats_per_bar')::numeric BETWEEN 1 AND 32
						AND (value ->> 'downbeat_phase_index')::numeric < (value ->> 'beats_per_bar')::numeric
					)
				)
				-- The Go decoder returns nil unless at least one timing fact survives.
				AND (
					(jsonb_typeof(value -> 'bpm') = 'number'
						AND (value ->> 'bpm')::numeric BETWEEN -1.7976931348623157e308::numeric AND 1.7976931348623157e308::numeric)
					OR (jsonb_typeof(value -> 'beat_anchor_ms') = 'number'
						AND (value ->> 'beat_anchor_ms')::numeric = trunc((value ->> 'beat_anchor_ms')::numeric)
						AND (value ->> 'beat_anchor_ms')::numeric BETWEEN 0 AND 9223372036854775807)
					OR (jsonb_typeof(value -> 'beats_per_bar') = 'number'
						AND (value ->> 'beats_per_bar')::numeric = trunc((value ->> 'beats_per_bar')::numeric)
						AND (value ->> 'beats_per_bar')::numeric BETWEEN 1 AND 32)
					OR (jsonb_typeof(value -> 'downbeat_phase_index') = 'number'
						AND (value ->> 'downbeat_phase_index')::numeric = trunc((value ->> 'downbeat_phase_index')::numeric)
						AND (value ->> 'downbeat_phase_index')::numeric BETWEEN 0 AND 9223372036854775807)
					OR (jsonb_typeof(value -> 'phrase_length_bars') = 'number'
						AND (value ->> 'phrase_length_bars')::numeric = trunc((value ->> 'phrase_length_bars')::numeric)
						AND (value ->> 'phrase_length_bars')::numeric BETWEEN 1 AND 9223372036854775807)
					OR (jsonb_typeof(value -> 'revision') = 'number'
						AND (value ->> 'revision')::numeric = trunc((value ->> 'revision')::numeric)
						AND (value ->> 'revision')::numeric BETWEEN 0 AND 9223372036854775807)
				)
			ORDER BY requires_schema DESC
			LIMIT 1
		)
		SELECT CASE
			WHEN jsonb_typeof(value -> 'bpm') = 'number'
				AND (value ->> 'bpm')::numeric BETWEEN 30 AND 300
				THEN (value ->> 'bpm')::DOUBLE PRECISION
		END
		FROM valid
	$$;

	CREATE OR REPLACE FUNCTION omp_effective_analysis_bpm(summary JSONB, overrides JSONB)
	RETURNS DOUBLE PRECISION
	LANGUAGE SQL
	IMMUTABLE
	PARALLEL SAFE
	AS $$
		SELECT COALESCE(
			public.omp_manual_timing_bpm(overrides),
			public.omp_compact_number_value(overrides, 'bpm'),
			public.omp_compact_number_value(summary, 'bpm')
		)
	$$;

	CREATE OR REPLACE FUNCTION omp_effective_analysis_camelot(summary JSONB, overrides JSONB)
	RETURNS TEXT
	LANGUAGE SQL
	IMMUTABLE
	PARALLEL SAFE
	AS $$
		SELECT COALESCE(
			public.omp_compact_camelot_value(overrides),
			public.omp_compact_camelot_value(summary)
		)
	$$;

	CREATE TABLE IF NOT EXISTS track_analysis (
		track_id BIGINT PRIMARY KEY REFERENCES tracks(id) ON DELETE CASCADE,
		schema_version INTEGER NOT NULL DEFAULT 1,
		status VARCHAR(32) NOT NULL DEFAULT 'pending',
		summary_json JSONB NOT NULL DEFAULT '{}'::jsonb,
		overrides_json JSONB NOT NULL DEFAULT '{}'::jsonb,
		effective_bpm DOUBLE PRECISION GENERATED ALWAYS AS (omp_effective_analysis_bpm(summary_json, overrides_json)) STORED,
		effective_camelot TEXT GENERATED ALWAYS AS (omp_effective_analysis_camelot(summary_json, overrides_json)) STORED,
		manual_override_revision BIGINT NOT NULL DEFAULT 0,
		manual_override_updated_at TIMESTAMP WITH TIME ZONE,
		artifacts_json JSONB NOT NULL DEFAULT '{}'::jsonb,
		provenance_json JSONB NOT NULL DEFAULT '{}'::jsonb,
		error TEXT,
		requested_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		started_at TIMESTAMP WITH TIME ZONE,
		completed_at TIMESTAMP WITH TIME ZONE,
		created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		CONSTRAINT chk_track_analysis_schema_version CHECK (schema_version >= 1),
		CONSTRAINT chk_track_analysis_manual_override_revision CHECK (manual_override_revision >= 0),
		CONSTRAINT chk_track_analysis_status CHECK (status IN ('pending', 'analyzing', 'analyzed', 'failed', 'stale', 'unsupported'))
	);
	CREATE INDEX IF NOT EXISTS idx_track_analysis_status ON track_analysis(status);
	CREATE INDEX IF NOT EXISTS idx_track_analysis_updated_at ON track_analysis(updated_at DESC);
	-- Private claim identity is worker-internal, not response provenance.
	ALTER TABLE track_analysis ADD COLUMN IF NOT EXISTS dispatch_token UUID;
	ALTER TABLE track_analysis ADD COLUMN IF NOT EXISTS overrides_json JSONB NOT NULL DEFAULT '{}'::jsonb;
	ALTER TABLE track_analysis ADD COLUMN IF NOT EXISTS manual_override_revision BIGINT NOT NULL DEFAULT 0;
	ALTER TABLE track_analysis ADD COLUMN IF NOT EXISTS manual_override_updated_at TIMESTAMP WITH TIME ZONE;
	ALTER TABLE track_analysis ADD COLUMN IF NOT EXISTS effective_bpm DOUBLE PRECISION GENERATED ALWAYS AS (omp_effective_analysis_bpm(summary_json, overrides_json)) STORED;
	ALTER TABLE track_analysis ADD COLUMN IF NOT EXISTS effective_camelot TEXT GENERATED ALWAYS AS (omp_effective_analysis_camelot(summary_json, overrides_json)) STORED;
	-- The composite partial index is the nearby query's hot path: Camelot is an
	-- equality candidate set and BPM is a bounded range. The scalar BPM index is
	-- retained for future BPM-only candidate generation.
	CREATE INDEX IF NOT EXISTS idx_track_analysis_effective_bpm
		ON track_analysis(effective_bpm)
		WHERE status = 'analyzed' AND effective_bpm IS NOT NULL;
	CREATE INDEX IF NOT EXISTS idx_track_analysis_effective_camelot_bpm
		ON track_analysis(effective_camelot, effective_bpm)
		WHERE status = 'analyzed' AND effective_camelot IS NOT NULL AND effective_bpm IS NOT NULL;

	-- Play Along has independent opt-in work and source-revision custody. Keep
	-- its chord chart out of the ordinary waveform/beat analysis writer.
	-- Only fresh durable ingestion can establish provider lyric evidence. Old
	-- rows remain NULL; neither metadata matching nor backfills grant egress.
	ALTER TABLE tracks ADD COLUMN IF NOT EXISTS play_along_lyric_source JSONB
		CHECK (play_along_lyric_source IS NULL OR (jsonb_typeof(play_along_lyric_source) = 'object'
			AND octet_length(play_along_lyric_source::text) <= 16384));
	CREATE TABLE IF NOT EXISTS track_play_along_chords (
		track_id BIGINT NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
		source_revision TEXT NOT NULL CHECK (octet_length(source_revision) = 64),
		analyzer_version TEXT NOT NULL CHECK (octet_length(analyzer_version) BETWEEN 1 AND 128),
		claim UUID NOT NULL,
		state TEXT NOT NULL CHECK (state IN ('pending', 'ready', 'failed')),
		lease_until TIMESTAMPTZ NOT NULL,
		chart JSONB CHECK (chart IS NULL OR (jsonb_typeof(chart) = 'object' AND octet_length(chart::text) <= 262144)),
		PRIMARY KEY (track_id, analyzer_version),
		CHECK ((state = 'ready') = (chart IS NOT NULL))
	);

	-- Stem separation artifacts are deliberately NOT overloaded onto
	-- track_analysis: they have a different lifecycle, a different model
	-- identity, and a different artifact class. track_analysis stays
	-- single-writer (the analyzer); the stems service only ever writes here.
	CREATE TABLE IF NOT EXISTS track_stems (
		id BIGSERIAL PRIMARY KEY,
		track_id BIGINT NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
		channel_set VARCHAR(64) NOT NULL,
		stem_model_version VARCHAR(128) NOT NULL,
		schema_version INTEGER NOT NULL DEFAULT 1,
		status VARCHAR(32) NOT NULL DEFAULT 'pending',
		source_file_hash VARCHAR(128) NOT NULL DEFAULT '',
		source_storage_key TEXT NOT NULL DEFAULT '',
		artifacts_json JSONB NOT NULL DEFAULT '{}'::jsonb,
		provenance_json JSONB NOT NULL DEFAULT '{}'::jsonb,
		error TEXT,
		requested_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		started_at TIMESTAMP WITH TIME ZONE,
		completed_at TIMESTAMP WITH TIME ZONE,
		created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		CONSTRAINT chk_track_stems_schema_version CHECK (schema_version >= 1),
		CONSTRAINT chk_track_stems_status CHECK (status IN ('pending', 'separating', 'ready', 'failed', 'stale')),
		CONSTRAINT uq_track_stems_identity UNIQUE (track_id, channel_set, stem_model_version)
	);
	-- Request generations and attempt tokens fence recovery/retries. Published
	-- metadata stays separate from the desired source while replacement runs.
	ALTER TABLE track_stems ADD COLUMN IF NOT EXISTS generation BIGINT NOT NULL DEFAULT 1;
	ALTER TABLE track_stems ADD COLUMN IF NOT EXISTS attempt_id TEXT NOT NULL DEFAULT '';
	ALTER TABLE track_stems ADD COLUMN IF NOT EXISTS published_manifest_json JSONB NOT NULL DEFAULT '{}'::jsonb;
	CREATE INDEX IF NOT EXISTS idx_track_stems_status ON track_stems(status);
	CREATE INDEX IF NOT EXISTS idx_track_stems_track ON track_stems(track_id);
	CREATE INDEX IF NOT EXISTS idx_track_stems_updated_at ON track_stems(updated_at DESC);

	CREATE TABLE IF NOT EXISTS play_events (
		id BIGSERIAL PRIMARY KEY,
		user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
		track_id BIGINT NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
		played_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
		context_type VARCHAR(32),
		context_id TEXT,
		skipped BOOLEAN NOT NULL DEFAULT FALSE
	);
	CREATE INDEX IF NOT EXISTS idx_play_events_user_played_at ON play_events(user_id, played_at DESC);
	ALTER TABLE play_events ADD COLUMN IF NOT EXISTS skipped BOOLEAN NOT NULL DEFAULT FALSE;

	-- DJ vibe pins: at most one live pin per user; upsert replaces the previous one.
	CREATE TABLE IF NOT EXISTS dj_pins (
		user_id UUID PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
		block_id TEXT NOT NULL,
		energy_low REAL NOT NULL,
		energy_high REAL NOT NULL,
		genres JSONB NOT NULL DEFAULT '[]',
		created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
		expires_at TIMESTAMPTZ NOT NULL
	);

	-- AcousticBrainz external-reference cache (issue #390). One row per
	-- MusicBrainz recording MBID, loaded one-time from the frozen CC0 dump by
	-- cmd/acousticbrainz-import. This is coverage REFERENCE data only — never
	-- ground truth, never an override of track_analysis (see
	-- docs/AUDIO_MIR_EVALS.md); BackfillAcousticBrainzSummary projects it only
	-- into fields the analyzer and user overrides left empty, provenance-tagged.
	CREATE TABLE IF NOT EXISTS mb_acousticbrainz (
		recording_mbid UUID PRIMARY KEY,
		bpm DOUBLE PRECISION,
		key_key TEXT,
		key_scale TEXT,
		camelot TEXT,
		source TEXT NOT NULL DEFAULT 'acousticbrainz',
		dump_revision TEXT NOT NULL DEFAULT '',
		retrieved_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		CONSTRAINT chk_mb_acousticbrainz_bpm CHECK (
			bpm IS NULL OR bpm BETWEEN 30 AND 300
		),
		CONSTRAINT chk_mb_acousticbrainz_payload CHECK (
			bpm IS NOT NULL OR camelot IS NOT NULL
		)
	);

	-- ListenBrainz labs similar-artists cache (issue #392). Exactly ONE row per
	-- artist MBID (the primary key); payload is the verbatim labs response for
	-- that artist so candidate expansion never re-hits upstream on a cache hit.
	-- The algorithm column records which pinned algorithm produced the row: a
	-- row whose algorithm differs from the currently pinned one reads back as a
	-- cache MISS and is overwritten by the next successful fetch, rather than
	-- coexisting as a second row. Rows older than the expansion service TTL
	-- (listenbrainz.DefaultCacheTTL) are refreshed on the next read, and are
	-- served as-is with their original retrieved_at when upstream is
	-- unavailable (stale-while-error). Mirrors the mb_acousticbrainz
	-- external-reference conventions: provenance fields (algorithm,
	-- retrieved_at) travel with every row and this table is coverage data
	-- only, never an authority over library facts.
	CREATE TABLE IF NOT EXISTS mb_listenbrainz_similar_artists (
		artist_mbid UUID PRIMARY KEY,
		algorithm TEXT NOT NULL,
		payload JSONB NOT NULL CHECK (jsonb_typeof(payload) = 'array'),
		retrieved_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		CONSTRAINT chk_mb_listenbrainz_algorithm CHECK (algorithm <> '')
	);

	CREATE TABLE IF NOT EXISTS research_jobs (
		id UUID PRIMARY KEY,
		user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
		idempotency_key VARCHAR(128) NOT NULL,
		request_hash VARCHAR(128) NOT NULL,
		request_snapshot JSONB NOT NULL,
		retry_safe BOOLEAN NOT NULL DEFAULT FALSE,
		query TEXT NOT NULL,
		providers JSONB NOT NULL,
		result_limit SMALLINT NOT NULL,
		assigned_variant VARCHAR(64) NOT NULL DEFAULT 'deterministic_only',
		variant_cohort VARCHAR(64) NOT NULL DEFAULT 'default',
		status VARCHAR(32) NOT NULL DEFAULT 'queued',
		cancel_requested BOOLEAN NOT NULL DEFAULT FALSE,
		terminal_reason VARCHAR(64),
		degradation_code VARCHAR(128),
		failure_class VARCHAR(64),
		failure_code VARCHAR(128),
		failure_message VARCHAR(2000),
		attempt_count INTEGER NOT NULL DEFAULT 0,
		max_attempts INTEGER NOT NULL DEFAULT 3,
		next_attempt_at TIMESTAMP WITH TIME ZONE,
		latest_revision_number BIGINT NOT NULL DEFAULT 0,
		event_sequence BIGINT NOT NULL DEFAULT 0,
		started_at TIMESTAMP WITH TIME ZONE,
		finished_at TIMESTAMP WITH TIME ZONE,
		created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		CONSTRAINT uq_research_jobs_id_user UNIQUE (id, user_id),
		CONSTRAINT uq_research_jobs_user_idempotency UNIQUE (user_id, idempotency_key),
		CONSTRAINT chk_research_jobs_idempotency_key CHECK (
			char_length(BTRIM(idempotency_key)) BETWEEN 1 AND 128
		),
		CONSTRAINT chk_research_jobs_request_hash CHECK (
			char_length(BTRIM(request_hash)) BETWEEN 16 AND 128
		),
		CONSTRAINT chk_research_jobs_query CHECK (
			char_length(BTRIM(query)) BETWEEN 1 AND 4096
		),
		CONSTRAINT chk_research_jobs_providers CHECK (
			jsonb_typeof(providers) = 'array'
			AND jsonb_array_length(providers) BETWEEN 1 AND 16
			AND octet_length(providers::text) <= 4096
		),
		CONSTRAINT chk_research_jobs_request_snapshot CHECK (
			jsonb_typeof(request_snapshot) = 'object'
			AND octet_length(request_snapshot::text) <= 65536
		),
		CONSTRAINT chk_research_jobs_limit CHECK (result_limit BETWEEN 1 AND 25),
		CONSTRAINT chk_research_jobs_assigned_variant CHECK (
			assigned_variant IN ('deterministic_only', 'direct_structured_judge', 'bounded_agent_dark_launch')
		),
		CONSTRAINT chk_research_jobs_variant_cohort CHECK (
			variant_cohort ~ '^[a-z0-9][a-z0-9._-]{0,63}$'
			AND variant_cohort !~* '(token|secret|password|api[-_]?key|bearer|^sk-)'
		),
		CONSTRAINT chk_research_jobs_status CHECK (
			status IN ('queued', 'running', 'cancel_requested', 'completed', 'degraded', 'cancelled')
		),
		CONSTRAINT chk_research_jobs_terminal_reason CHECK (
			terminal_reason IS NULL OR char_length(BTRIM(terminal_reason)) BETWEEN 1 AND 64
		),
		CONSTRAINT chk_research_jobs_degradation_code CHECK (
			degradation_code IS NULL OR degradation_code IN (
				'model_disabled', 'model_unavailable', 'budget_exhausted', 'transient', 'timeout',
				'runner_terminal', 'validation_rejected', 'safety_rejected', 'enhancement_rejected', 'lease_expired', 'no_candidates'
			)
		),
		CONSTRAINT chk_research_jobs_failure_class CHECK (
			failure_class IS NULL OR failure_class IN ('transient', 'terminal', 'safety', 'validation', 'timeout')
		),
		CONSTRAINT chk_research_jobs_failure_code CHECK (
			failure_code IS NULL OR char_length(BTRIM(failure_code)) BETWEEN 1 AND 128
		),
		CONSTRAINT chk_research_jobs_failure_message CHECK (
			failure_message IS NULL OR char_length(BTRIM(failure_message)) BETWEEN 1 AND 2000
		),
		CONSTRAINT chk_research_jobs_attempts CHECK (
			attempt_count >= 0 AND max_attempts BETWEEN 1 AND 10 AND attempt_count <= max_attempts
		),
		CONSTRAINT chk_research_jobs_counters CHECK (
			latest_revision_number >= 0 AND event_sequence >= 0
		)
	);
	CREATE INDEX IF NOT EXISTS idx_research_jobs_user_created
		ON research_jobs(user_id, created_at DESC);
	CREATE INDEX IF NOT EXISTS idx_research_jobs_queued_claim
		ON research_jobs(next_attempt_at, created_at, id) WHERE status = 'queued';

	CREATE TABLE IF NOT EXISTS research_runs (
		id UUID PRIMARY KEY,
		job_id UUID NOT NULL,
		user_id UUID NOT NULL,
		attempt INTEGER NOT NULL,
		status VARCHAR(32) NOT NULL DEFAULT 'running',
		lease_owner VARCHAR(128),
		lease_token UUID,
		lease_until TIMESTAMP WITH TIME ZONE,
		last_heartbeat_at TIMESTAMP WITH TIME ZONE,
		failure_class VARCHAR(64),
		failure_code VARCHAR(128),
		retryable BOOLEAN NOT NULL DEFAULT FALSE,
		slot_released BOOLEAN NOT NULL DEFAULT FALSE,
		started_at TIMESTAMP WITH TIME ZONE,
		finished_at TIMESTAMP WITH TIME ZONE,
		created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		terminal_telemetry JSONB,
		CONSTRAINT uq_research_runs_id_job_user UNIQUE (id, job_id, user_id),
		CONSTRAINT uq_research_runs_job_attempt UNIQUE (job_id, attempt),
		CONSTRAINT fk_research_runs_job_owner FOREIGN KEY (job_id, user_id)
			REFERENCES research_jobs(id, user_id) ON DELETE CASCADE,
		CONSTRAINT chk_research_runs_attempt CHECK (attempt >= 1),
		CONSTRAINT chk_research_runs_status CHECK (
			status IN ('running', 'completed', 'degraded', 'cancelled', 'timed_out', 'lease_lost')
		),
		CONSTRAINT chk_research_runs_lease_owner CHECK (
			lease_owner IS NULL OR char_length(BTRIM(lease_owner)) BETWEEN 1 AND 128
		),
		CONSTRAINT chk_research_runs_lease_shape CHECK (
			(lease_owner IS NULL AND lease_token IS NULL AND lease_until IS NULL)
			OR (lease_owner IS NOT NULL AND lease_token IS NOT NULL AND lease_until IS NOT NULL)
		),
		CONSTRAINT chk_research_runs_failure_class CHECK (
			failure_class IS NULL OR failure_class IN ('transient', 'terminal', 'safety', 'validation', 'timeout')
		),
		CONSTRAINT chk_research_runs_failure_code CHECK (
			failure_code IS NULL OR char_length(BTRIM(failure_code)) BETWEEN 1 AND 128
		),
		CONSTRAINT chk_research_runs_terminal_telemetry CHECK (
			terminal_telemetry IS NULL OR (jsonb_typeof(terminal_telemetry) = 'object' AND octet_length(terminal_telemetry::text) <= 16384)
		)
	);
	CREATE INDEX IF NOT EXISTS idx_research_runs_job_created
		ON research_runs(job_id, created_at DESC);
	CREATE INDEX IF NOT EXISTS idx_research_runs_expired_lease
		ON research_runs(lease_until, id)
		WHERE status = 'running' AND lease_until IS NOT NULL;

	CREATE TABLE IF NOT EXISTS research_revisions (
		id UUID PRIMARY KEY,
		job_id UUID NOT NULL,
		user_id UUID NOT NULL,
		run_id UUID,
		kind VARCHAR(16) NOT NULL,
		revision_number BIGINT NOT NULL,
		stage VARCHAR(64) NOT NULL,
		candidate_snapshot JSONB NOT NULL,
		result_snapshot JSONB NOT NULL,
		provenance_snapshot JSONB NOT NULL,
		created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		CONSTRAINT uq_research_revisions_id_job_user UNIQUE (id, job_id, user_id),
		CONSTRAINT uq_research_revisions_job_number UNIQUE (job_id, revision_number),
		CONSTRAINT fk_research_revisions_job_owner FOREIGN KEY (job_id, user_id)
			REFERENCES research_jobs(id, user_id) ON DELETE CASCADE,
		CONSTRAINT fk_research_revisions_run_owner FOREIGN KEY (run_id, job_id, user_id)
			REFERENCES research_runs(id, job_id, user_id) ON DELETE CASCADE,
		CONSTRAINT chk_research_revisions_number CHECK (revision_number >= 1),
		CONSTRAINT chk_research_revisions_kind CHECK (kind IN ('baseline', 'enhancement')),
		CONSTRAINT chk_research_revisions_stage CHECK (stage IN ('baseline', 'direct_judge', 'deep_agent')),
		CONSTRAINT chk_research_revisions_kind_run CHECK (
			(kind = 'baseline' AND run_id IS NULL)
			OR (kind = 'enhancement' AND run_id IS NOT NULL)
		),
		CONSTRAINT chk_research_revisions_candidate_snapshot CHECK (
			jsonb_typeof(candidate_snapshot) = 'object'
			AND octet_length(candidate_snapshot::text) <= 65536
		),
		CONSTRAINT chk_research_revisions_result_snapshot CHECK (
			jsonb_typeof(result_snapshot) = 'object'
			AND octet_length(result_snapshot::text) <= 65536
		),
		CONSTRAINT chk_research_revisions_provenance_snapshot CHECK (
			jsonb_typeof(provenance_snapshot) = 'object'
			AND octet_length(provenance_snapshot::text) <= 65536
		)
	);
	CREATE INDEX IF NOT EXISTS idx_research_revisions_job_number
		ON research_revisions(job_id, revision_number DESC);

	CREATE OR REPLACE FUNCTION reject_research_revision_mutation()
	RETURNS TRIGGER AS $$
	BEGIN
		-- Permit foreign-key cascading deletes when a parent job is removed.
		IF TG_OP = 'DELETE' AND pg_trigger_depth() > 1 THEN
			RETURN OLD;
		END IF;
		RAISE EXCEPTION 'research revisions are immutable';
	END;
	$$ LANGUAGE plpgsql;
	DROP TRIGGER IF EXISTS trg_research_revisions_immutable ON research_revisions;
	CREATE TRIGGER trg_research_revisions_immutable
		BEFORE UPDATE OR DELETE ON research_revisions
		FOR EACH ROW EXECUTE FUNCTION reject_research_revision_mutation();

	CREATE TABLE IF NOT EXISTS research_events (
		id BIGSERIAL PRIMARY KEY,
		job_id UUID NOT NULL REFERENCES research_jobs(id) ON DELETE CASCADE,
		sequence BIGINT NOT NULL,
		kind VARCHAR(32) NOT NULL,
		payload JSONB NOT NULL DEFAULT '{}'::jsonb,
		created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		CONSTRAINT uq_research_events_job_sequence UNIQUE (job_id, sequence),
		CONSTRAINT chk_research_events_sequence CHECK (sequence >= 1),
		CONSTRAINT chk_research_events_kind CHECK (
			kind IN (
				'created', 'revision_appended', 'claimed', 'lease_renewed', 'lease_recovered', 'degraded',
				'cancel_requested', 'cancelled', 'retried', 'completed', 'reviewed', 'runner_terminal'
			)
		),
		CONSTRAINT chk_research_events_payload CHECK (
			jsonb_typeof(payload) = 'object' AND octet_length(payload::text) <= 16384
		)
	);
	CREATE INDEX IF NOT EXISTS idx_research_events_job_sequence
		ON research_events(job_id, sequence);

	CREATE TABLE IF NOT EXISTS research_reviews (
		id UUID PRIMARY KEY,
		job_id UUID NOT NULL,
		revision_id UUID NOT NULL,
		user_id UUID NOT NULL,
		candidate_id VARCHAR(256) NOT NULL,
		action VARCHAR(16) NOT NULL,
		reason VARCHAR(2000),
		idempotency_key VARCHAR(128) NOT NULL,
		created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		CONSTRAINT uq_research_reviews_user_idempotency UNIQUE (user_id, idempotency_key),
		CONSTRAINT fk_research_reviews_revision_owner FOREIGN KEY (revision_id, job_id, user_id)
			REFERENCES research_revisions(id, job_id, user_id) ON DELETE CASCADE,
		CONSTRAINT chk_research_reviews_candidate_id CHECK (
			char_length(BTRIM(candidate_id)) BETWEEN 1 AND 256
		),
		CONSTRAINT chk_research_reviews_action CHECK (action IN ('accepted', 'overridden')),
		CONSTRAINT chk_research_reviews_reason CHECK (
			reason IS NULL OR char_length(BTRIM(reason)) BETWEEN 1 AND 2000
		),
		CONSTRAINT chk_research_reviews_idempotency_key CHECK (
			char_length(BTRIM(idempotency_key)) BETWEEN 1 AND 128
		)
	);
	CREATE INDEX IF NOT EXISTS idx_research_reviews_revision_created
		ON research_reviews(revision_id, created_at DESC);
	CREATE INDEX IF NOT EXISTS idx_research_reviews_user_created
		ON research_reviews(user_id, created_at DESC);
	ALTER TABLE source_selection_decisions
		ADD COLUMN IF NOT EXISTS research_review_id UUID;
	ALTER TABLE source_selection_decisions
		DROP CONSTRAINT IF EXISTS fk_source_selection_decisions_research_review;
	ALTER TABLE source_selection_decisions
		ADD CONSTRAINT fk_source_selection_decisions_research_review
		FOREIGN KEY (research_review_id) REFERENCES research_reviews(id) ON DELETE CASCADE;
	CREATE TABLE IF NOT EXISTS research_user_daily_budgets (
		user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
		budget_day DATE NOT NULL,
		reserved_units BIGINT NOT NULL DEFAULT 0,
		consumed_units BIGINT NOT NULL DEFAULT 0,
		created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		PRIMARY KEY (user_id, budget_day),
		CONSTRAINT chk_research_user_daily_budgets_units CHECK (
			reserved_units >= 0 AND consumed_units >= 0
		)
	);
	CREATE INDEX IF NOT EXISTS idx_research_user_daily_budgets_day
		ON research_user_daily_budgets(budget_day, user_id);

	CREATE TABLE IF NOT EXISTS research_user_runtime_slots (
		user_id UUID PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
		active_run_count INTEGER NOT NULL DEFAULT 0,
		updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
		CONSTRAINT chk_research_user_runtime_slots_active_runs CHECK (active_run_count >= 0)
	);

	-- Search text without accents, so "beyonce" finds "Beyoncé". It must agree with
	-- textfold.Fold, which folds what people type. Frozen like the functions above:
	-- idx_tracks_search is built from its results, so a change needs a new function
	-- and a new index.
	CREATE OR REPLACE FUNCTION omp_search_fold(value TEXT)
	RETURNS TEXT
	LANGUAGE SQL
	IMMUTABLE
	PARALLEL SAFE
	AS $$
		SELECT CASE WHEN octet_length(value) = char_length(value) THEN lower(value)
			ELSE replace(replace(replace(replace(translate(
				normalize(regexp_replace(lower(normalize(value, NFKD)), '[\u0300-\u036f]', '', 'g'), NFC),
				'øłđðı', 'olddi'), 'ß', 'ss'), 'æ', 'ae'), 'œ', 'oe'), 'þ', 'th')
		END
	$$;
	CREATE INDEX IF NOT EXISTS idx_tracks_search ON tracks USING GIN (to_tsvector('english', omp_search_fold(COALESCE(title, '') || ' ' || COALESCE(artist, '') || ' ' || COALESCE(album, ''))));
	DROP INDEX IF EXISTS idx_tracks_fulltext; -- the same index before folding

	-- Romaji search keys, written in the background by internal/romaji/indexer. A
	-- NULL user_id is the track's own names; otherwise it is that user's override.
	-- source is the text the keys came from, so keys for old names never match.
	CREATE TABLE IF NOT EXISTS track_romaji (
		track_id BIGINT NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
		user_id UUID,
		source TEXT NOT NULL,
		version INTEGER NOT NULL,
		keys TSVECTOR NOT NULL,
		UNIQUE NULLS NOT DISTINCT (track_id, user_id),
		FOREIGN KEY (user_id, track_id) REFERENCES track_metadata_overrides(user_id, track_id) ON DELETE CASCADE
	);
	CREATE INDEX IF NOT EXISTS idx_track_romaji_keys ON track_romaji USING GIN (keys);

	-- A public projection and a single atomic upstream watermark. Neither implies
	-- membership, storage rights, nor a private user's identification of a file.
	CREATE TABLE IF NOT EXISTS catalog_publication (
		id SMALLINT PRIMARY KEY CHECK (id=1),
		sequence BIGINT NOT NULL CHECK (sequence>0),
		as_of TIMESTAMPTZ NOT NULL,
		digest TEXT NOT NULL CHECK (digest ~ '^[0-9a-f]{64}$'),
		published_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
	);
	CREATE TABLE IF NOT EXISTS catalog_entries (
		kind TEXT NOT NULL CHECK (kind IN ('song','album','artist')),
		mbid UUID NOT NULL,
		record JSONB NOT NULL,
		title_key TEXT COLLATE "C" NOT NULL,
		terms TSVECTOR NOT NULL,
		artist_ids UUID[] NOT NULL,
		album_ids UUID[] NOT NULL,
		released_on DATE,
		weight INTEGER NOT NULL,
		duration_ms INTEGER NOT NULL,
		PRIMARY KEY (kind,mbid)
	);
	CREATE INDEX IF NOT EXISTS idx_catalog_title ON catalog_entries (title_key,weight DESC,kind,mbid);
	CREATE INDEX IF NOT EXISTS idx_catalog_terms ON catalog_entries USING GIN (terms);
	CREATE INDEX IF NOT EXISTS idx_catalog_featured_terms ON catalog_entries USING GIN (terms) WHERE weight>=8;
	CREATE INDEX IF NOT EXISTS idx_catalog_artists ON catalog_entries USING GIN (artist_ids);
	CREATE INDEX IF NOT EXISTS idx_catalog_albums ON catalog_entries USING GIN (album_ids);
	CREATE INDEX IF NOT EXISTS idx_catalog_releases ON catalog_entries (released_on DESC NULLS LAST,weight DESC,mbid)
		WHERE kind='album' AND released_on IS NOT NULL;

	CREATE TABLE IF NOT EXISTS catalog_neighbors (
		recording_id UUID PRIMARY KEY,
		kind TEXT NOT NULL DEFAULT 'song' CHECK (kind='song'),
		algorithm TEXT NOT NULL,
		related UUID[] NOT NULL CHECK (cardinality(related)<=100),
		retrieved_at TIMESTAMPTZ NOT NULL,
		FOREIGN KEY(kind,recording_id) REFERENCES catalog_entries(kind,mbid) ON DELETE CASCADE
	);

	-- A provider upload, not a title, account or recording guess, owns one
	-- create-only download attempt. An empty receipt is a bounded claim. The
	-- same immutable key fences completion, later adoption and retirement.
	CREATE TABLE IF NOT EXISTS song_downloads (
		storage_key TEXT PRIMARY KEY CHECK (storage_key ~ '^download-source/v1/[0-9a-f-]{36}[.]mp3$'),
		upload_id UUID UNIQUE,
		hold_until TIMESTAMPTZ NOT NULL,
		source_file_hash TEXT CHECK (source_file_hash ~ '^sha256:[0-9a-f]{64}$'),
		file_size_bytes BIGINT CHECK (file_size_bytes BETWEEN 1 AND 10000000),
		sample_rate INTEGER CHECK (sample_rate IN (44100,48000)),
		frames INTEGER CHECK (frames BETWEEN 1 AND 600*sample_rate),
		bitrate_kbps INTEGER CHECK (bitrate_kbps>0),
		recording_id UUID,
		put_pending BOOLEAN NOT NULL DEFAULT FALSE,
		CHECK (NOT put_pending OR file_size_bytes IS NOT NULL),
		CHECK (source_file_hash IS NULL OR (file_size_bytes IS NOT NULL AND NOT put_pending)),
		CHECK (num_nonnulls(source_file_hash,sample_rate,frames,bitrate_kbps) IN (0,4))
	);
	-- Existing downloads lack checked transfer evidence. Never backfill it
	-- from display metadata or a later listener's job.
	ALTER TABLE song_downloads
		ADD COLUMN IF NOT EXISTS lyric_stream_ms INTEGER CHECK (lyric_stream_ms BETWEEN 1000 AND 3600000),
		ADD COLUMN IF NOT EXISTS lyric_proof_hash TEXT CHECK (
			(lyric_proof_hash IS NULL AND lyric_stream_ms IS NULL) OR
			(lyric_proof_hash IS NOT NULL AND lyric_proof_hash ~ '^[0-9a-f]{64}$'
			 AND lyric_stream_ms IS NOT NULL AND source_file_hash IS NOT NULL));
	CREATE INDEX IF NOT EXISTS idx_song_downloads_expiry ON song_downloads(hold_until);

	-- Operator-provisioned objects are independent of tracks. Only an explicit
	-- Save binds one to a shared track. Withdrawal retires the grant, not the
	-- retained asset receipt or any saved music.
	CREATE TABLE IF NOT EXISTS catalog_grants (
		source_id UUID PRIMARY KEY,
		recording_id UUID NOT NULL,
		track_id BIGINT UNIQUE REFERENCES tracks(id) ON DELETE RESTRICT,
		storage_key TEXT NOT NULL,
		source_file_hash TEXT NOT NULL CHECK (source_file_hash ~ '^sha256:[0-9a-f]{64}$'),
		file_size_bytes BIGINT NOT NULL CHECK (file_size_bytes BETWEEN 1 AND 10000000),
		sample_rate INTEGER NOT NULL CHECK (sample_rate IN (44100,48000)),
		frames INTEGER NOT NULL CHECK (frames BETWEEN 1 AND 600*sample_rate),
		rights_ref TEXT NOT NULL CHECK (length(btrim(rights_ref)) BETWEEN 1 AND 256),
		can_save BOOLEAN NOT NULL DEFAULT FALSE,
		expires_at TIMESTAMPTZ NOT NULL,
		granted_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
		ready_at TIMESTAMPTZ,
		revoked_at TIMESTAMPTZ
	);
	-- An approved network recording can reference the download processor's
	-- exact master. A disconnected, retained receipt stays revoked; only a
	-- fresh approval can bind the same file to a new presentation.
	DO $$ BEGIN
		IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='catalog_grants'::regclass AND conname='catalog_grants_audio_key') THEN
			ALTER TABLE catalog_grants DROP CONSTRAINT IF EXISTS catalog_grants_storage_key_check,
				DROP CONSTRAINT IF EXISTS catalog_grants_storage_key_key,
				ADD CONSTRAINT catalog_grants_audio_key CHECK (storage_key ~ '^(catalog-audio|download-source)/v1/[0-9a-f-]{36}[.]mp3$');
		END IF;
	END $$;
	CREATE UNIQUE INDEX IF NOT EXISTS idx_catalog_grants_live_key ON catalog_grants(storage_key)
		WHERE revoked_at IS NULL OR storage_key LIKE 'catalog-audio/%';
	CREATE INDEX IF NOT EXISTS idx_catalog_grants_recording ON catalog_grants (recording_id);

	-- A household has one procurement queue, off until an operator connects
	-- an origin. An offer is a request for a recording, not a playback grant
	-- or a Library membership. Only a verified full object gets a grant.
	CREATE TABLE IF NOT EXISTS radio_origins (
		id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
		provider TEXT NOT NULL CHECK (provider IN ('youtube','soundcloud','local')),
		rights_ref TEXT NOT NULL CHECK (length(btrim(rights_ref)) BETWEEN 1 AND 256),
		expires_at TIMESTAMPTZ NOT NULL,
		enabled BOOLEAN NOT NULL DEFAULT TRUE
	);
	CREATE UNIQUE INDEX IF NOT EXISTS idx_radio_origins_enabled ON radio_origins(provider) WHERE enabled;
	CREATE TABLE IF NOT EXISTS radio_media (
		recording_id UUID PRIMARY KEY,
		source_id UUID NOT NULL UNIQUE DEFAULT gen_random_uuid(),
		record JSONB NOT NULL CHECK (record->>'kind'='song' AND record->>'mbid'=recording_id::text AND octet_length(record::text)<=32768),
		origin_id UUID REFERENCES radio_origins(id),
		provider_source UUID,
		priority SMALLINT NOT NULL DEFAULT 0 CHECK (priority BETWEEN 0 AND 3),
		requested_at TIMESTAMPTZ NOT NULL DEFAULT now(),
		touched_at TIMESTAMPTZ NOT NULL DEFAULT now(),
		retry_at TIMESTAMPTZ,
		lease UUID,
		lease_until TIMESTAMPTZ,
		CHECK ((lease IS NULL)=(lease_until IS NULL)),
		CHECK ((origin_id IS NULL)=(provider_source IS NULL))
	);
	CREATE INDEX IF NOT EXISTS idx_radio_jobs ON radio_media(priority DESC,requested_at) WHERE priority>0;
	CREATE INDEX IF NOT EXISTS idx_radio_age ON radio_media(touched_at);
	CREATE TABLE IF NOT EXISTS radio_offers (
		user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
		source_id UUID NOT NULL REFERENCES radio_media(source_id) ON DELETE CASCADE,
		expires_at TIMESTAMPTZ NOT NULL,
		successor UUID,
		PRIMARY KEY (user_id,source_id)
	);
	CREATE INDEX IF NOT EXISTS idx_radio_offers_ref ON radio_offers(source_id,expires_at);
	-- The intent precedes the immutable PUT. Remove it in the transaction
	-- publishing the grant; crashed writers and evictions leave a retryable key.
	CREATE TABLE IF NOT EXISTS radio_retirements (
		storage_key TEXT PRIMARY KEY CHECK (storage_key ~ '^catalog-audio/v1/[0-9a-f-]{36}[.]mp3$'),
		after_at TIMESTAMPTZ NOT NULL
	);
	CREATE TABLE IF NOT EXISTS catalog_source_rejections (
		user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
		recording_id UUID NOT NULL,
		source_id UUID NOT NULL,
		rejected_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
		PRIMARY KEY (user_id,recording_id,source_id)
	);
	ALTER TABLE catalog_source_rejections ADD COLUMN IF NOT EXISTS rejection_id UUID NOT NULL DEFAULT gen_random_uuid();
	ALTER TABLE catalog_source_rejections ADD COLUMN IF NOT EXISTS label TEXT NOT NULL DEFAULT 'Hidden source' CHECK (octet_length(label) BETWEEN 1 AND 192);

	-- Single-row environment marker (issue #407). protected = TRUE means "this
	-- database holds human-owned data": automated test helpers and teardown
	-- tooling MUST refuse to truncate, drop, or restore over it.
	--
	-- The flag is flipped BY HAND on a dogfood/staging database, never by code:
	--   UPDATE omp_environment SET name = 'dogfood', protected = TRUE, updated_at = NOW();
	-- Migrate() only ever inserts the default row when it is missing, so replaying
	-- the schema on a protected database keeps protected = TRUE. Fresh and
	-- throwaway databases stay protected = FALSE and behave exactly as before.
	CREATE TABLE IF NOT EXISTS omp_environment (
		id SMALLINT PRIMARY KEY DEFAULT 1 CHECK (id = 1),
		name TEXT NOT NULL DEFAULT 'unnamed',
		protected BOOLEAN NOT NULL DEFAULT FALSE,
		updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW()
	);
	INSERT INTO omp_environment (id) VALUES (1) ON CONFLICT (id) DO NOTHING;

	`

	_, err = db.Exec(schema)
	if err != nil {
		return fmt.Errorf("failed to run migrations: %w", err)
	}
	if err := db.refreshTrackAnalysisStatusConstraint(); err != nil {
		return err
	}
	if err := db.refreshTrackAnalysisOverrideRevisionConstraint(); err != nil {
		return err
	}
	if err := db.refreshResearchSchemaConstraints(); err != nil {
		return err
	}
	if err := db.refreshSourceSelectionSchemaConstraints(); err != nil {
		return err
	}

	// Best-effort: enable pg_trgm for fuzzy/typo-tolerant local search. This is
	// intentionally OUTSIDE the required schema above and MUST NOT be fatal:
	// CREATE EXTENSION can require privileges (superuser) the runtime user may not
	// have. If it fails, we log it and keep TrigramEnabled false so search degrades
	// gracefully to the FTS path — the server still starts and search still works.
	db.TrigramEnabled = db.tryEnableTrigram()

	// Schema work is done: verify that the stored generated projections still agree
	// with the frozen omp_* definitions just (re)created above. Best-effort and
	// bounded; a mismatch means a function body was edited in place and deployed
	// rows are stale, which must be loud but must never block startup.
	db.logGeneratedProjectionDrift(context.Background())

	return nil
}

// refreshSourceSelectionSchemaConstraints upgrades only databases whose
// session catalog still carries the pre-neutral NOT NULL recommendation field.
// The action-matching constraint name exists in both contracts, so it is not a
// reliable upgrade signal. Existing accepted/overridden decisions remain
// readable; new discovery sessions intentionally persist no recommendation and
// record `selected`.
func (db *DB) refreshSourceSelectionSchemaConstraints() error {
	var legacySessionRecommendationRequired bool
	err := db.QueryRow(`
		SELECT is_nullable = 'NO'
		FROM information_schema.columns
		WHERE table_schema = current_schema()
			AND table_name = 'source_selection_sessions'
			AND column_name = 'recommended_candidate_id'
	`).Scan(&legacySessionRecommendationRequired)
	if err != nil {
		return fmt.Errorf("inspect source-selection legacy schema: %w", err)
	}
	if !legacySessionRecommendationRequired {
		return nil
	}

	_, err = db.Exec(`
		ALTER TABLE source_selection_sessions
			ALTER COLUMN recommended_candidate_id DROP NOT NULL;
		ALTER TABLE source_selection_sessions
			DROP CONSTRAINT IF EXISTS chk_source_selection_sessions_recommended_candidate_id;
		ALTER TABLE source_selection_sessions
			ADD CONSTRAINT chk_source_selection_sessions_recommended_candidate_id CHECK (
				recommended_candidate_id IS NULL
				OR char_length(BTRIM(recommended_candidate_id)) BETWEEN 1 AND 256
			);

		ALTER TABLE source_selection_decisions
			ALTER COLUMN recommended_candidate_id DROP NOT NULL;
		ALTER TABLE source_selection_decisions
			DROP CONSTRAINT IF EXISTS chk_source_selection_decisions_recommended_candidate_id;
		ALTER TABLE source_selection_decisions
			ADD CONSTRAINT chk_source_selection_decisions_recommended_candidate_id CHECK (
				recommended_candidate_id IS NULL
				OR char_length(BTRIM(recommended_candidate_id)) BETWEEN 1 AND 256
			);
		ALTER TABLE source_selection_decisions
			DROP CONSTRAINT IF EXISTS chk_source_selection_decisions_action;
		ALTER TABLE source_selection_decisions
			ADD CONSTRAINT chk_source_selection_decisions_action CHECK (
				action IN ('selected', 'accepted', 'overridden')
			);
		ALTER TABLE source_selection_decisions
			DROP CONSTRAINT IF EXISTS chk_source_selection_decisions_action_matches_recommendation;
		ALTER TABLE source_selection_decisions
			ADD CONSTRAINT chk_source_selection_decisions_action_matches_recommendation CHECK (
				(recommended_candidate_id IS NULL AND action = 'selected')
				OR (recommended_candidate_id IS NOT NULL AND (
					(action = 'accepted' AND selected_candidate_id = recommended_candidate_id)
					OR (action = 'overridden' AND selected_candidate_id <> recommended_candidate_id)
				))
			) NOT VALID;
	`)
	if err != nil {
		return fmt.Errorf("refresh source-selection schema constraints: %w", err)
	}
	return nil
}

func (db *DB) refreshResearchSchemaConstraints() error {
	_, err := db.Exec(`
		DROP TRIGGER IF EXISTS trg_research_revisions_immutable ON research_revisions;

		ALTER TABLE research_jobs ADD COLUMN IF NOT EXISTS assigned_variant VARCHAR(64);
		ALTER TABLE research_jobs ADD COLUMN IF NOT EXISTS variant_cohort VARCHAR(64);
		UPDATE research_jobs SET assigned_variant = 'deterministic_only' WHERE assigned_variant IS NULL OR assigned_variant NOT IN ('deterministic_only', 'direct_structured_judge', 'bounded_agent_dark_launch');
		UPDATE research_jobs SET variant_cohort = 'default' WHERE variant_cohort IS NULL OR variant_cohort !~ '^[a-z0-9][a-z0-9._-]{0,63}$' OR variant_cohort ~* '(token|secret|password|api[-_]?key|bearer|^sk-)';
		ALTER TABLE research_jobs ALTER COLUMN assigned_variant SET DEFAULT 'deterministic_only';
		ALTER TABLE research_jobs ALTER COLUMN assigned_variant SET NOT NULL;
		ALTER TABLE research_jobs ALTER COLUMN variant_cohort SET DEFAULT 'default';
		ALTER TABLE research_jobs ALTER COLUMN variant_cohort SET NOT NULL;
		ALTER TABLE research_jobs DROP CONSTRAINT IF EXISTS chk_research_jobs_assigned_variant;
		ALTER TABLE research_jobs ADD CONSTRAINT chk_research_jobs_assigned_variant CHECK (
			assigned_variant IN ('deterministic_only', 'direct_structured_judge', 'bounded_agent_dark_launch')
		);
		ALTER TABLE research_jobs DROP CONSTRAINT IF EXISTS chk_research_jobs_variant_cohort;
		ALTER TABLE research_jobs ADD CONSTRAINT chk_research_jobs_variant_cohort CHECK (
			variant_cohort ~ '^[a-z0-9][a-z0-9._-]{0,63}$'
			AND variant_cohort !~* '(token|secret|password|api[-_]?key|bearer|^sk-)'
		);
		CREATE OR REPLACE FUNCTION reject_research_job_variant_mutation()
		RETURNS TRIGGER AS $$
		BEGIN
			IF NEW.assigned_variant IS DISTINCT FROM OLD.assigned_variant
				OR NEW.variant_cohort IS DISTINCT FROM OLD.variant_cohort THEN
				RAISE EXCEPTION 'research job variant assignment is immutable';
			END IF;
			RETURN NEW;
		END;
		$$ LANGUAGE plpgsql;
		DROP TRIGGER IF EXISTS trg_research_jobs_variant_immutable ON research_jobs;
		CREATE TRIGGER trg_research_jobs_variant_immutable
			BEFORE UPDATE OF assigned_variant, variant_cohort ON research_jobs
			FOR EACH ROW EXECUTE FUNCTION reject_research_job_variant_mutation();

		ALTER TABLE research_jobs ADD COLUMN IF NOT EXISTS request_snapshot JSONB;
		UPDATE research_jobs SET request_snapshot = '{}'::jsonb WHERE request_snapshot IS NULL;
		ALTER TABLE research_jobs ALTER COLUMN request_snapshot SET NOT NULL;
		ALTER TABLE research_jobs ADD COLUMN IF NOT EXISTS retry_safe BOOLEAN NOT NULL DEFAULT FALSE;
		UPDATE research_jobs
		SET status = CASE status
			WHEN 'cancelling' THEN 'cancel_requested'
			WHEN 'succeeded' THEN 'completed'
			WHEN 'failed' THEN 'degraded'
			ELSE status
		END;
		UPDATE research_jobs SET result_limit = 25 WHERE result_limit > 25;
		ALTER TABLE research_jobs DROP CONSTRAINT IF EXISTS chk_research_jobs_request_snapshot;
		ALTER TABLE research_jobs ADD CONSTRAINT chk_research_jobs_request_snapshot CHECK (
			jsonb_typeof(request_snapshot) = 'object' AND octet_length(request_snapshot::text) <= 65536
		);
		ALTER TABLE research_jobs DROP CONSTRAINT IF EXISTS chk_research_jobs_limit;
		ALTER TABLE research_jobs ADD CONSTRAINT chk_research_jobs_limit CHECK (result_limit BETWEEN 1 AND 25);
		ALTER TABLE research_jobs DROP CONSTRAINT IF EXISTS chk_research_jobs_status;
		ALTER TABLE research_jobs ADD CONSTRAINT chk_research_jobs_status CHECK (
			status IN ('queued', 'running', 'cancel_requested', 'completed', 'degraded', 'cancelled')
		);
		ALTER TABLE research_jobs DROP CONSTRAINT IF EXISTS chk_research_jobs_degradation_code;
		ALTER TABLE research_jobs ADD CONSTRAINT chk_research_jobs_degradation_code CHECK (
			degradation_code IS NULL OR degradation_code IN (
				'model_disabled', 'model_unavailable', 'budget_exhausted', 'transient', 'timeout',
				'runner_terminal', 'validation_rejected', 'safety_rejected', 'enhancement_rejected', 'lease_expired', 'no_candidates'
			)
		);
		ALTER TABLE research_jobs DROP CONSTRAINT IF EXISTS chk_research_jobs_failure_class;
		ALTER TABLE research_jobs ADD CONSTRAINT chk_research_jobs_failure_class CHECK (
			failure_class IS NULL OR failure_class IN ('transient', 'terminal', 'safety', 'validation', 'timeout')
		);

		UPDATE research_runs
		SET status = CASE status
			WHEN 'queued' THEN 'running'
			WHEN 'leased' THEN 'running'
			WHEN 'succeeded' THEN 'completed'
			WHEN 'failed' THEN 'degraded'
			ELSE status
		END;
		ALTER TABLE research_runs ALTER COLUMN status SET DEFAULT 'running';
		ALTER TABLE research_runs ADD COLUMN IF NOT EXISTS terminal_telemetry JSONB;
		ALTER TABLE research_runs DROP CONSTRAINT IF EXISTS chk_research_runs_terminal_telemetry;
		ALTER TABLE research_runs ADD CONSTRAINT chk_research_runs_terminal_telemetry CHECK (
			terminal_telemetry IS NULL OR (jsonb_typeof(terminal_telemetry) = 'object' AND octet_length(terminal_telemetry::text) <= 16384)
		);
		ALTER TABLE research_runs DROP CONSTRAINT IF EXISTS chk_research_runs_status;
		ALTER TABLE research_runs ADD CONSTRAINT chk_research_runs_status CHECK (
			status IN ('running', 'completed', 'degraded', 'cancelled', 'timed_out', 'lease_lost')
		);
		ALTER TABLE research_runs DROP CONSTRAINT IF EXISTS chk_research_runs_failure_class;
		ALTER TABLE research_runs ADD CONSTRAINT chk_research_runs_failure_class CHECK (
			failure_class IS NULL OR failure_class IN ('transient', 'terminal', 'safety', 'validation', 'timeout')
		);
		DROP INDEX IF EXISTS idx_research_runs_expired_lease;
		CREATE INDEX idx_research_runs_expired_lease
			ON research_runs(lease_until, id)
			WHERE status = 'running' AND lease_until IS NOT NULL;

		ALTER TABLE source_selection_decisions ADD COLUMN IF NOT EXISTS research_review_id UUID;
		ALTER TABLE source_selection_decisions DROP CONSTRAINT IF EXISTS chk_source_selection_decisions_origin;
		ALTER TABLE source_selection_decisions ADD CONSTRAINT chk_source_selection_decisions_origin CHECK (
			origin IN ('discovery', 'direct_url', 'playlist_explicit', 'research')
		);
		ALTER TABLE source_selection_decisions DROP CONSTRAINT IF EXISTS chk_source_selection_decisions_research_review;
		ALTER TABLE source_selection_decisions ADD CONSTRAINT chk_source_selection_decisions_research_review CHECK (
			(origin = 'research' AND session_id IS NULL AND research_review_id IS NOT NULL)
			OR (origin <> 'research' AND research_review_id IS NULL)
		);
		ALTER TABLE source_selection_decisions DROP CONSTRAINT IF EXISTS fk_source_selection_decisions_research_review;
		ALTER TABLE source_selection_decisions ADD CONSTRAINT fk_source_selection_decisions_research_review
			FOREIGN KEY (research_review_id) REFERENCES research_reviews(id) ON DELETE CASCADE;
		CREATE UNIQUE INDEX IF NOT EXISTS idx_source_selection_decisions_one_per_research_review
			ON source_selection_decisions(research_review_id) WHERE research_review_id IS NOT NULL;

		ALTER TABLE research_revisions ADD COLUMN IF NOT EXISTS kind VARCHAR(16);
		DROP INDEX IF EXISTS uq_research_revisions_terminal_run;
		ALTER TABLE research_revisions DROP COLUMN IF EXISTS is_terminal;
		UPDATE research_revisions
		SET kind = CASE WHEN run_id IS NULL THEN 'baseline' ELSE 'enhancement' END
		WHERE kind IS NULL OR kind NOT IN ('baseline', 'enhancement');
		UPDATE research_revisions
		SET stage = CASE WHEN kind = 'baseline' THEN 'baseline' ELSE 'deep_agent' END
		WHERE stage NOT IN ('baseline', 'direct_judge', 'deep_agent');
		ALTER TABLE research_revisions ALTER COLUMN kind SET NOT NULL;
		ALTER TABLE research_revisions DROP CONSTRAINT IF EXISTS chk_research_revisions_stage;
		ALTER TABLE research_revisions ADD CONSTRAINT chk_research_revisions_stage CHECK (
			stage IN ('baseline', 'direct_judge', 'deep_agent')
		);
		ALTER TABLE research_revisions DROP CONSTRAINT IF EXISTS chk_research_revisions_kind;
		ALTER TABLE research_revisions ADD CONSTRAINT chk_research_revisions_kind CHECK (
			kind IN ('baseline', 'enhancement')
		);
		ALTER TABLE research_revisions DROP CONSTRAINT IF EXISTS chk_research_revisions_kind_run;
		ALTER TABLE research_revisions ADD CONSTRAINT chk_research_revisions_kind_run CHECK (
			(kind = 'baseline' AND run_id IS NULL)
			OR (kind = 'enhancement' AND run_id IS NOT NULL)
		);

		UPDATE research_events
		SET kind = CASE kind
			WHEN 'queued' THEN 'created'
			WHEN 'progress' THEN 'revision_appended'
			WHEN 'revision' THEN 'revision_appended'
			WHEN 'retry_scheduled' THEN 'retried'
			WHEN 'failed' THEN 'degraded'
			ELSE kind
		END;
		ALTER TABLE research_events DROP CONSTRAINT IF EXISTS chk_research_events_kind;
		ALTER TABLE research_events ADD CONSTRAINT chk_research_events_kind CHECK (
			kind IN (
				'created', 'revision_appended', 'claimed', 'lease_renewed', 'lease_recovered', 'degraded',
				'cancel_requested', 'cancelled', 'retried', 'completed', 'reviewed', 'runner_terminal'
			)
		);
		CREATE TRIGGER trg_research_revisions_immutable
			BEFORE UPDATE OR DELETE ON research_revisions
			FOR EACH ROW EXECUTE FUNCTION reject_research_revision_mutation();
	`)
	if err != nil {
		return fmt.Errorf("failed to refresh research schema constraints: %w", err)
	}
	return nil
}

func (db *DB) refreshTrackAnalysisStatusConstraint() error {
	_, err := db.Exec(`
		ALTER TABLE track_analysis DROP CONSTRAINT IF EXISTS chk_track_analysis_status;
		ALTER TABLE track_analysis ADD CONSTRAINT chk_track_analysis_status
			CHECK (status IN ('pending', 'analyzing', 'analyzed', 'failed', 'stale', 'unsupported'));
	`)
	if err != nil {
		return fmt.Errorf("failed to refresh track_analysis status constraint: %w", err)
	}
	return nil
}

func (db *DB) refreshTrackAnalysisOverrideRevisionConstraint() error {
	_, err := db.Exec(`
		ALTER TABLE track_analysis DROP CONSTRAINT IF EXISTS chk_track_analysis_manual_override_revision;
		ALTER TABLE track_analysis ADD CONSTRAINT chk_track_analysis_manual_override_revision
			CHECK (manual_override_revision >= 0);
	`)
	if err != nil {
		return fmt.Errorf("failed to refresh track_analysis manual override revision constraint: %w", err)
	}
	return nil
}

// tryEnableTrigram installs the pg_trgm extension and its supporting trigram GIN
// indexes on tracks(title)/tracks(artist). Every step is best-effort: any failure
// is logged and results in a false return so callers know the fuzzy fallback is
// unavailable. It never returns an error, so it can never abort startup.
func (db *DB) tryEnableTrigram() bool {
	if _, err := db.Exec(`CREATE EXTENSION IF NOT EXISTS pg_trgm`); err != nil {
		log.Printf("db: pg_trgm extension unavailable; fuzzy search disabled, FTS still works: %v", err)
		return false
	}

	// Trigram GIN indexes accelerate the similarity() fallback. If index creation
	// fails the fallback still works (just slower), so we only log and continue.
	for _, stmt := range []string{
		`CREATE INDEX IF NOT EXISTS idx_tracks_title_trgm ON tracks USING GIN (title gin_trgm_ops)`,
		`CREATE INDEX IF NOT EXISTS idx_tracks_artist_trgm ON tracks USING GIN (artist gin_trgm_ops)`,
		`CREATE INDEX IF NOT EXISTS idx_catalog_featured_typo ON catalog_entries USING GIN (title_key gin_trgm_ops) WHERE weight>=8`,
	} {
		if _, err := db.Exec(stmt); err != nil {
			log.Printf("db: failed to create trigram index (fuzzy search may be slower): %v", err)
		}
	}

	return true
}

// generatedProjectionProbeSampleLimit bounds the probe to a PK-ordered head sample
// so startup cost stays flat regardless of table size.
const generatedProjectionProbeSampleLimit = 1000

type generatedProjectionProbe struct {
	Table      string
	KeyColumn  string
	Column     string
	Expression string
}

// generatedProjectionProbes must list EVERY GENERATED ALWAYS ... STORED column in
// the schema above; TestGeneratedProjectionProbeCoversEveryGeneratedColumn enforces it.
var generatedProjectionProbes = []generatedProjectionProbe{
	{Table: "track_analysis", KeyColumn: "track_id", Column: "effective_bpm", Expression: "omp_effective_analysis_bpm(summary_json, overrides_json)"},
	{Table: "track_analysis", KeyColumn: "track_id", Column: "effective_camelot", Expression: "omp_effective_analysis_camelot(summary_json, overrides_json)"},
}

type generatedProjectionDriftReport struct {
	Probe            generatedProjectionProbe
	Sampled          int
	Mismatched       int
	FirstMismatchKey sql.NullInt64
	Skipped          bool  // table empty in the sampled range; nothing to compare
	Err              error // probe query failed; never fatal
}

// checkGeneratedProjectionDrift compares the stored value of every registered
// GENERATED ALWAYS ... STORED projection against a fresh evaluation of the same
// expression over a bounded, PK-ordered head sample. It exists because
// PostgreSQL does not recompute stored generated columns when CREATE OR REPLACE
// swaps the underlying function body, so an in-place edit to a frozen omp_*
// function leaves deployed rows silently stale (see the FROZEN PROJECTION
// INTERFACE block above). It returns exactly one report per registered probe, in
// order, and never returns an error: a failed probe is reported via the report's
// Err field so a diagnostic can never abort startup.
func (db *DB) checkGeneratedProjectionDrift(ctx context.Context) []generatedProjectionDriftReport {
	reports := make([]generatedProjectionDriftReport, 0, len(generatedProjectionProbes))
	for _, probe := range generatedProjectionProbes {
		report := generatedProjectionDriftReport{Probe: probe}

		// Every Sprintf input below is a compile-time constant from
		// generatedProjectionProbes -- identifiers and an SQL expression owned by
		// this file. No user data ever reaches this string, and the probe is
		// read-only (SELECT only; it never ALTERs or UPDATEs anything).
		query := fmt.Sprintf(`
			SELECT
				COUNT(*),
				COUNT(*) FILTER (WHERE stored IS DISTINCT FROM recomputed),
				MIN(sample_key) FILTER (WHERE stored IS DISTINCT FROM recomputed)
			FROM (
				SELECT %[2]s AS sample_key, %[3]s AS stored, %[4]s AS recomputed
				FROM %[1]s
				ORDER BY %[2]s
				LIMIT %[5]d
			) AS sample
		`, probe.Table, probe.KeyColumn, probe.Column, probe.Expression, generatedProjectionProbeSampleLimit)

		var sampled, mismatched int
		var firstMismatchKey sql.NullInt64
		if err := db.QueryRowContext(ctx, query).Scan(&sampled, &mismatched, &firstMismatchKey); err != nil {
			report.Err = err
			reports = append(reports, report)
			continue
		}

		report.Sampled = sampled
		report.Mismatched = mismatched
		report.FirstMismatchKey = firstMismatchKey
		// Nothing in the sampled range means nothing to compare; stay quiet rather
		// than reporting a clean result we did not actually observe.
		report.Skipped = sampled == 0
		reports = append(reports, report)
	}
	return reports
}

// logGeneratedProjectionDrift runs checkGeneratedProjectionDrift and reports the
// outcome through the package logger. Clean and empty-table startups stay silent;
// a mismatch is logged loudly with the remediation pointer. Like tryEnableTrigram
// it never returns an error, so it can never abort startup.
func (db *DB) logGeneratedProjectionDrift(ctx context.Context) {
	for _, report := range db.checkGeneratedProjectionDrift(ctx) {
		switch {
		case report.Skipped:
			// Table empty in the sampled range; nothing to say.
		case report.Err != nil:
			log.Printf("db: generated projection drift probe unavailable for %s.%s: %v",
				report.Probe.Table, report.Probe.Column, report.Err)
		case report.Mismatched > 0:
			log.Printf("db: PROJECTION DRIFT: %s.%s differs from a fresh evaluation of %s in %d of %d sampled rows (first %s=%d). A frozen omp_* function body was edited in place; PostgreSQL does not recompute stored generated columns on CREATE OR REPLACE. See the FROZEN PROJECTION INTERFACE block in internal/db/db.go and backend/internal/db/migrations/README.md for the versioned-function upgrade path.",
				report.Probe.Table,
				report.Probe.Column,
				report.Probe.Expression,
				report.Mismatched,
				report.Sampled,
				report.Probe.KeyColumn,
				report.FirstMismatchKey.Int64,
			)
		}
	}
}
