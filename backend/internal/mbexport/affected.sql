-- Called inside the same repeatable-read snapshot as the watermark and rows.
-- Follow surviving edges to their roots. If an edge itself moved/disappeared,
-- the journal also contains its OLD and NEW owner keys. A deleted or rekeyed
-- root keeps its original public gid in the journal.
WITH changes AS MATERIALIZED (
    SELECT DISTINCT t.source, t.ref, t.gid, t.parent_group
    FROM soundq_mb.packet p JOIN soundq_mb.touched t ON t.xid=p.xid
    WHERE p.seq>$1 AND p.seq<=$2
), credits(id) AS (
    SELECT ref FROM changes WHERE source IN ('artist_credit','artist_credit_name')
    UNION
    SELECT n.artist_credit FROM changes c JOIN musicbrainz.artist_credit_name n ON n.artist=c.ref
    WHERE c.source='artist'
), editions(id) AS (
    SELECT ref FROM changes WHERE source IN ('release','release_country','release_unknown_country')
), albums(id) AS (
    SELECT ref FROM changes WHERE source='release_group_alias'
    UNION SELECT parent_group FROM changes WHERE source='release'
    UNION SELECT r.release_group FROM editions e JOIN musicbrainz.release r ON r.id=e.id
    UNION SELECT g.id FROM credits c JOIN musicbrainz.release_group g ON g.artist_credit=c.id
), media(id) AS (
    SELECT ref FROM changes WHERE source='medium'
    UNION SELECT m.id FROM editions e JOIN musicbrainz.medium m ON m.release=e.id
    UNION SELECT m.id FROM changes c JOIN musicbrainz.release r ON r.release_group=c.ref
          JOIN musicbrainz.medium m ON m.release=r.id WHERE c.source='release_group'
), links(id) AS (
    SELECT ref FROM changes WHERE source IN ('link','link_attribute')
    UNION SELECT l.id FROM changes c JOIN musicbrainz.link l ON l.link_type=c.ref WHERE c.source='link_type'
), songs(id) AS (
    SELECT ref FROM changes WHERE source IN ('recording_alias','track','l_recording_url')
    UNION SELECT t.recording FROM media m JOIN musicbrainz.track t ON t.medium=m.id AND NOT t.is_data_track
    UNION SELECT r.id FROM credits c JOIN musicbrainz.recording r ON r.artist_credit=c.id
    UNION SELECT u.entity0 FROM links l JOIN musicbrainz.l_recording_url u ON u.link=l.id
    UNION SELECT u.entity0 FROM changes c JOIN musicbrainz.l_recording_url u ON u.entity1=c.ref WHERE c.source='url'
)
SELECT CASE source WHEN 'artist' THEN 'artist' WHEN 'recording' THEN 'song' WHEN 'release_group' THEN 'album' END AS kind,
       gid AS mbid FROM changes WHERE gid IS NOT NULL
UNION SELECT 'artist', a.gid FROM changes c JOIN musicbrainz.artist a ON a.id=c.ref WHERE c.source IN ('artist_alias','credited_artist')
UNION SELECT 'album', g.gid FROM albums a JOIN musicbrainz.release_group g ON g.id=a.id
UNION SELECT 'song', r.gid FROM songs s JOIN musicbrainz.recording r ON r.id=s.id AND NOT r.video
ORDER BY 1,2
