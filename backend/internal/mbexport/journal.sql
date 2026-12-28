-- Operator install, ONCE on a stopped, verified schema-31 mbslave mirror.
-- Never run on SoundQ or on an upstream server. See docs/catalog-replica.md.
BEGIN;
SET LOCAL search_path = pg_catalog;
SET LOCAL lock_timeout = '10s';
LOCK TABLE musicbrainz.replication_control IN SHARE ROW EXCLUSIVE MODE;
CREATE SCHEMA soundq_mb;
REVOKE ALL ON SCHEMA soundq_mb FROM PUBLIC;

-- The replication_control UPDATE may appear anywhere in the packet. Bind its
-- changes by *local transaction*, not the sequence visible at a row trigger.
CREATE TABLE soundq_mb.packet (
    seq integer PRIMARY KEY CHECK (seq > 0),
    xid xid8 UNIQUE NOT NULL DEFAULT pg_current_xact_id(),
    as_of timestamptz NOT NULL CHECK (isfinite(as_of)),
    key_count bigint CHECK (key_count >= 0)
);
CREATE TABLE soundq_mb.touched (
    xid xid8 NOT NULL DEFAULT pg_current_xact_id()
        REFERENCES soundq_mb.packet(xid) ON DELETE CASCADE DEFERRABLE INITIALLY DEFERRED,
    source text NOT NULL,
    ref integer NOT NULL,
    gid uuid,             -- old and new public identity, even after deletion
    parent_group integer, -- both owners of a moved release
    UNIQUE NULLS NOT DISTINCT (xid, source, ref, gid, parent_group)
);
DO $$
BEGIN
    INSERT INTO soundq_mb.packet(seq, as_of, key_count)
    SELECT current_replication_sequence, last_replication_date, 0
    FROM musicbrainz.replication_control
    WHERE id=1 AND current_schema_sequence=31
      AND (SELECT count(*) FROM musicbrainz.replication_control)=1;
    IF NOT FOUND THEN RAISE EXCEPTION 'expected a single schema-31 replication point'; END IF;
END $$;

-- mbslave has entity0/entity1 indexes but no reverse lookup by link.
CREATE INDEX soundq_recording_url_link ON musicbrainz.l_recording_url(link);

CREATE FUNCTION soundq_mb.capture() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
    fields text[] := string_to_array(TG_ARGV[0], ' ');
    prior jsonb := to_jsonb(OLD);
    current_row jsonb := to_jsonb(NEW);
    image jsonb;
BEGIN
    IF current_setting('session_replication_role') <> 'origin' THEN
        RAISE EXCEPTION 'expected ordinary mbslave DML';
    END IF;
    IF TG_OP='UPDATE' AND NOT EXISTS (
        SELECT FROM unnest(fields) f WHERE prior->f IS DISTINCT FROM current_row->f
    ) THEN RETURN NULL; END IF;
    FOREACH image IN ARRAY ARRAY[prior,current_row] LOOP
        IF image IS NULL OR (TG_TABLE_NAME='recording' AND (image->>'video')::boolean) THEN
            CONTINUE;
        END IF;
        INSERT INTO soundq_mb.touched(source,ref,gid,parent_group)
        VALUES (TG_TABLE_NAME, (image->>fields[1])::integer,
                CASE WHEN TG_TABLE_NAME IN ('artist','recording','release_group') THEN (image->>'gid')::uuid END,
                CASE WHEN TG_TABLE_NAME='release' THEN (image->>'release_group')::integer END)
        ON CONFLICT DO NOTHING;
        -- Moving a credit changes the name evidence for both artists. Unlike
        -- an artist rename it does not invalidate all of their other releases.
        IF TG_TABLE_NAME='artist_credit_name' AND prior->'artist' IS DISTINCT FROM current_row->'artist' THEN
            INSERT INTO soundq_mb.touched(source,ref) VALUES ('credited_artist', (image->>'artist')::integer)
            ON CONFLICT DO NOTHING;
        END IF;
    END LOOP;
    RETURN NULL;
END $$;

CREATE FUNCTION soundq_mb.advance() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
    IF TG_OP <> 'UPDATE' OR NEW.id<>1 OR OLD.id<>1 OR NEW.current_schema_sequence<>31
       OR OLD.current_schema_sequence<>31
       OR NEW.current_replication_sequence IS DISTINCT FROM OLD.current_replication_sequence+1
       OR NEW.last_replication_date < OLD.last_replication_date
       OR NOT EXISTS (SELECT FROM soundq_mb.packet
                      WHERE seq=OLD.current_replication_sequence AND as_of=OLD.last_replication_date)
    THEN RAISE EXCEPTION 'non-contiguous MusicBrainz packet'; END IF;
    INSERT INTO soundq_mb.packet(seq,as_of)
    VALUES (NEW.current_replication_sequence, NEW.last_replication_date);
    RETURN NULL;
END $$;

CREATE FUNCTION soundq_mb.no_truncate() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'truncate breaks the SoundQ journal; reseed a separate mirror';
END $$;

CREATE FUNCTION soundq_mb.seal() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
    IF NOT (SELECT ok FROM soundq_mb.coverage) THEN
        RAISE EXCEPTION 'incomplete SoundQ journal triggers';
    END IF;
    UPDATE soundq_mb.packet SET key_count=(SELECT count(*) FROM soundq_mb.touched WHERE xid=NEW.xid)
    WHERE xid=NEW.xid;
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER soundq_seal AFTER INSERT ON soundq_mb.packet
DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION soundq_mb.seal();
ALTER TABLE soundq_mb.packet ENABLE ALWAYS TRIGGER soundq_seal;

-- First column = dependency key. Ignore changes to unprojected counters,
-- timestamps and edit state, in particular artist_credit.ref_count churn.
DO $$
DECLARE w record;
BEGIN
    FOR w IN SELECT * FROM (VALUES
        ('artist','id gid name sort_name comment'),
        ('artist_alias','artist name sort_name'),
        ('artist_credit','id name'),
        ('artist_credit_name','artist_credit position artist name'),
        ('release_group','id gid name artist_credit comment'),
        ('release_group_alias','release_group name sort_name'),
        ('recording','id gid name artist_credit length comment video'),
        ('recording_alias','recording name sort_name'),
        ('release','id release_group name status'),
        ('release_country','release date_year date_month date_day'),
        ('release_unknown_country','release date_year date_month date_day'),
        ('medium','id release'),
        ('track','recording medium name is_data_track'),
        ('l_recording_url','entity0 entity1 link'),
        ('url','id url'),
        ('link','id link_type ended attribute_count'),
        ('link_attribute','link attribute_type'),
        ('link_type','id gid entity_type0 entity_type1'),
        ('replication_control',NULL)
    ) AS watched(rel,fields) LOOP
        IF w.fields IS NULL THEN
            CREATE TRIGGER soundq_capture AFTER INSERT OR UPDATE OR DELETE ON musicbrainz.replication_control
            FOR EACH ROW EXECUTE FUNCTION soundq_mb.advance();
        ELSE
            IF EXISTS (SELECT FROM unnest(string_to_array(w.fields,' ')) f
                       WHERE NOT EXISTS (SELECT FROM pg_attribute WHERE attrelid=format('musicbrainz.%I',w.rel)::regclass
                                         AND attname=f AND NOT attisdropped)) THEN
                RAISE EXCEPTION 'unexpected schema for %',w.rel;
            END IF;
            EXECUTE format('CREATE TRIGGER soundq_capture AFTER INSERT OR UPDATE OR DELETE ON musicbrainz.%I
                            FOR EACH ROW EXECUTE FUNCTION soundq_mb.capture(%L)',w.rel,w.fields);
        END IF;
        EXECUTE format('CREATE TRIGGER soundq_no_truncate BEFORE TRUNCATE ON musicbrainz.%I
                        FOR EACH STATEMENT EXECUTE FUNCTION soundq_mb.no_truncate()',w.rel);
        EXECUTE format('ALTER TABLE musicbrainz.%I ENABLE ALWAYS TRIGGER soundq_capture',w.rel);
        EXECUTE format('ALTER TABLE musicbrainz.%I ENABLE ALWAYS TRIGGER soundq_no_truncate',w.rel);
    END LOOP;
END $$;

-- Re-created or disabled triggers require requalification, not silent replay.
CREATE TABLE soundq_mb.installed AS
SELECT t.oid AS trigger_id, t.tgrelid, t.tgfoid
FROM pg_trigger t JOIN pg_proc p ON p.oid=t.tgfoid
WHERE p.pronamespace='soundq_mb'::regnamespace;
CREATE VIEW soundq_mb.coverage AS
SELECT count(*)=2*19+1 AND count(t.oid)=count(*) AS ok -- capture + truncate guards, plus commit seal
FROM soundq_mb.installed i LEFT JOIN pg_trigger t
  ON t.oid=i.trigger_id AND t.tgrelid=i.tgrelid AND t.tgfoid=i.tgfoid AND t.tgenabled='A';
COMMIT;