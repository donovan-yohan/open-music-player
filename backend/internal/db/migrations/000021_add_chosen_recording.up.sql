-- Reference note only; the canonical schema is backend/internal/db/db.go.
--
-- The catalog song a download was asked for, resolved by the server. It is not in
-- metadata_json, which the queue route fills from the client's request.
ALTER TABLE download_jobs ADD COLUMN IF NOT EXISTS recording JSONB;
-- The catalog song one account added a shared track as. It is that account's own
-- statement and never evidence for another one.
ALTER TABLE track_metadata_overrides ADD COLUMN IF NOT EXISTS recording JSONB;
