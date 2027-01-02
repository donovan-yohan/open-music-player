-- What an edition adds to replica.sql, on the same schema-31 mirror.
SET search_path TO musicbrainz;
CREATE TABLE area(id int PRIMARY KEY, name varchar NOT NULL);
CREATE TABLE country_area(area int PRIMARY KEY);
CREATE TABLE iso_3166_1(area int NOT NULL, code char(2) PRIMARY KEY);
CREATE TABLE release_status(id int PRIMARY KEY, name varchar NOT NULL);
CREATE TABLE release_group_primary_type(id int PRIMARY KEY, name varchar NOT NULL);
CREATE TABLE medium_format(id int PRIMARY KEY, name varchar NOT NULL);
CREATE TABLE release_gid_redirect(gid uuid PRIMARY KEY, new_id int NOT NULL);
CREATE TABLE release_group_gid_redirect(gid uuid PRIMARY KEY, new_id int NOT NULL);
ALTER TABLE release_group ADD type int;
ALTER TABLE release ADD gid uuid, ADD artist_credit int, ADD barcode varchar, ADD comment varchar NOT NULL DEFAULT '';
ALTER TABLE medium ADD position int NOT NULL DEFAULT 1, ADD format int;
ALTER TABLE track ADD gid uuid, ADD position int, ADD number text, ADD artist_credit int, ADD length int;

INSERT INTO area VALUES (1,'Austria'),(2,'Belgium'),(3,'Åland Islands'),(4,'[Worldwide]'),(5,'Albania'),(6,'Graz');
INSERT INTO country_area VALUES (1),(2),(3),(4),(5);
INSERT INTO iso_3166_1 VALUES (1,'AT'),(2,'BE'),(3,'AX'),(4,'XW'),(5,'AL');
INSERT INTO release_status VALUES (1,'Official'),(3,'Bootleg'),(6,'Cancelled');
INSERT INTO release_group_primary_type VALUES (1,'Album'),(3,'EP');
INSERT INTO medium_format VALUES (1,'CD'),(12,'Digital Media');

UPDATE release_group SET type=3 WHERE id=1;
UPDATE release SET gid=('40000000-0000-4000-8000-0000000000'||id)::uuid, artist_credit=1;
UPDATE release SET comment='deluxe', artist_credit=2 WHERE id=11;
-- The same day in two countries: people read Åland before Albania, bytes don't.
DELETE FROM release_country WHERE release=10;
INSERT INTO release_country VALUES (10,5,2022,2,28),(10,3,2022,2,28),(10,1,2022,3,1);
INSERT INTO release(id,release_group,name,status,gid,artist_credit,barcode) VALUES
 (14,1,'Spring',1,'40000000-0000-4000-8000-000000000014',1,NULL),
 (15,1,'Spring',3,'40000000-0000-4000-8000-000000000015',1,'');
INSERT INTO release_country VALUES (14,4,2022,2,28),(15,4,2022,2,28);
INSERT INTO release_group(id,gid,name,artist_credit) VALUES (3,'20000000-0000-4000-8000-000000000003',chr(12288),2);

UPDATE medium SET position=2, format=1 WHERE id=101;
INSERT INTO medium(id,release,position,format) VALUES (105,10,1,12);
DELETE FROM track WHERE medium=101;
INSERT INTO track(id,recording,medium,name,is_data_track,gid,position,number,artist_credit,length) VALUES
 (20,1,105,'Bloom',false,'50000000-0000-4000-8000-000000000020',1,'1',1,200123),
 (21,1,105,'Bloom (reprise)',false,'50000000-0000-4000-8000-000000000021',2,'2',2,NULL),
 (22,3,101,' ',false,'50000000-0000-4000-8000-000000000022',0,'0',1,5000),
 (23,2,101,'Bloom (live)',false,'50000000-0000-4000-8000-000000000023',1,'A1',1,201000),
 (24,4,101,'Film',true,'50000000-0000-4000-8000-000000000024',2,'2',1,90000);
UPDATE track SET gid=('50000000-0000-4000-8000-00000000000'||id)::uuid, position=id, number=id, artist_credit=1 WHERE id<10;
UPDATE track SET position=1 WHERE id IN (2,3);
UPDATE track SET position=2 WHERE id=4;
INSERT INTO release_group_gid_redirect VALUES ('20000000-0000-4000-8000-00000000000a',1);
INSERT INTO release_gid_redirect VALUES ('40000000-0000-4000-8000-00000000000a',10);
RESET search_path;
