-- Reference note only; the canonical schema is backend/internal/db/db.go.
--
-- Songs added from the catalog keep their title, artist and album, but show as
-- edited and lose their cover, track number and In Library state.
ALTER TABLE track_metadata_overrides DROP COLUMN IF EXISTS recording;
ALTER TABLE download_jobs DROP COLUMN IF EXISTS recording;
