-- Only projected schema-31 columns, with synthetic rows and no network dependency.
CREATE SCHEMA musicbrainz;
SET search_path TO musicbrainz;
CREATE TABLE replication_control(id serial PRIMARY KEY, current_schema_sequence int NOT NULL,
 current_replication_sequence int, last_replication_date timestamptz);
CREATE TABLE artist(id serial PRIMARY KEY, gid uuid UNIQUE NOT NULL, name varchar NOT NULL,
 sort_name varchar NOT NULL, comment varchar(255) NOT NULL DEFAULT '');
CREATE TABLE artist_alias(id serial PRIMARY KEY, artist int NOT NULL, name varchar NOT NULL, sort_name varchar NOT NULL);
CREATE TABLE artist_credit(id serial PRIMARY KEY, name varchar NOT NULL, ref_count int);
CREATE TABLE artist_credit_name(artist_credit int NOT NULL, position smallint NOT NULL,
 artist int NOT NULL, name varchar NOT NULL, join_phrase text NOT NULL DEFAULT '', PRIMARY KEY(artist_credit,position));
CREATE TABLE release_group(id serial PRIMARY KEY, gid uuid UNIQUE NOT NULL, name varchar NOT NULL,
 artist_credit int NOT NULL, comment varchar(255) NOT NULL DEFAULT '');
CREATE TABLE release_group_alias(id serial PRIMARY KEY, release_group int NOT NULL, name varchar NOT NULL, sort_name varchar NOT NULL);
CREATE TABLE recording(id serial PRIMARY KEY, gid uuid UNIQUE NOT NULL, name varchar NOT NULL,
 artist_credit int NOT NULL, length int, comment varchar(255) NOT NULL DEFAULT '', video boolean NOT NULL DEFAULT false);
CREATE TABLE recording_alias(id serial PRIMARY KEY, recording int NOT NULL, name varchar NOT NULL, sort_name varchar NOT NULL);
CREATE TABLE release(id serial PRIMARY KEY, release_group int NOT NULL, name varchar NOT NULL, status int);
CREATE TABLE release_country(release int NOT NULL, country int NOT NULL, date_year smallint, date_month smallint, date_day smallint,
 PRIMARY KEY(release,country));
CREATE TABLE release_unknown_country(release int PRIMARY KEY, date_year smallint, date_month smallint, date_day smallint);
CREATE TABLE medium(id serial PRIMARY KEY, release int NOT NULL);
CREATE TABLE track(id serial PRIMARY KEY, recording int NOT NULL, medium int NOT NULL,
 name varchar NOT NULL, is_data_track boolean NOT NULL DEFAULT false);
CREATE TABLE l_recording_url(id serial PRIMARY KEY, link int NOT NULL, entity0 int NOT NULL, entity1 int NOT NULL);
CREATE TABLE url(id serial PRIMARY KEY, url text NOT NULL);
CREATE TABLE link(id serial PRIMARY KEY, link_type int NOT NULL, ended boolean NOT NULL DEFAULT false, attribute_count int NOT NULL DEFAULT 0);
CREATE TABLE link_attribute(link int NOT NULL, attribute_type int NOT NULL, PRIMARY KEY(link,attribute_type));
CREATE TABLE link_type(id serial PRIMARY KEY, gid uuid NOT NULL, entity_type0 varchar(50) NOT NULL, entity_type1 varchar(50) NOT NULL);

INSERT INTO replication_control VALUES (1,31,40,'2024-05-20 10:00:00+02');
INSERT INTO artist VALUES (1,'10000000-0000-4000-8000-000000000001','Áster','Aster','duo'),
 (2,'10000000-0000-4000-8000-000000000002','Birch','Birch',''),
 (3,'10000000-0000-4000-8000-000000000003','Unrelated','Unrelated','');
INSERT INTO artist_alias VALUES (1,1,'アスター','アスター');
INSERT INTO artist_credit VALUES (1,'Á. + Birch',5),(2,'Birch',1);
INSERT INTO artist_credit_name VALUES (1,0,1,'Á.',' + '),(1,1,2,'Birch',''),(2,0,2,'Birch','');
INSERT INTO release_group VALUES (1,'20000000-0000-4000-8000-000000000001','Spring',1,'single'),
 (2,'20000000-0000-4000-8000-000000000002','Seasons',1,'album');
INSERT INTO release_group_alias VALUES (1,1,'Printemps','Printemps');
INSERT INTO recording VALUES (1,'30000000-0000-4000-8000-000000000001','Bloom',1,200000,'studio',false),
 (2,'30000000-0000-4000-8000-000000000002','Bloom',1,201000,'live in 2020',false),
 (3,'30000000-0000-4000-8000-000000000003','Standalone',2,NULL,'',false),
 (4,'30000000-0000-4000-8000-000000000004','Film',1,90000,'',true);
INSERT INTO recording_alias VALUES (1,1,'Floraison','Floraison');
INSERT INTO release VALUES (10,1,'Spring',1),(11,1,'Spring deluxe',1),(12,2,'Seasons',1),(13,2,'Cancelled',6);
INSERT INTO release_country VALUES (10,1,2022,2,28),(10,2,2022,3,1),(11,1,2023,NULL,NULL),(13,1,1990,12,5);
INSERT INTO release_unknown_country VALUES (12,2027,9,NULL);
INSERT INTO medium VALUES (101,10),(102,11),(103,12),(104,13);
INSERT INTO track VALUES (1,1,101,'Bloom',false),(2,1,102,'Bloom (alt title)',false),
 (3,1,103,'Bloom',false),(4,2,103,'Bloom (live)',false),(5,2,101,'Data',true);
INSERT INTO link_type VALUES (268,'7e41ef12-a124-4324-afdb-fdbae687a89c','recording','url'),
 (979,'b5f3058a-666c-406f-aafb-f9249fc7b122','recording','url'),(999,'10000000-0000-4000-8000-000000000010','recording','url');
INSERT INTO link VALUES (11,268,false,0),(12,268,true,0),(13,268,false,1),(14,999,false,0),(15,979,false,0);
INSERT INTO url VALUES (1,'https://music.youtube.com/watch?v=abcDEF123_-'),(2,'https://soundcloud.com/example/bloom'),
 (3,'https://soundcloud.com/example/other'),(4,'https://soundcloud.com/example/bloom?secret_token=private');
INSERT INTO l_recording_url VALUES (1,15,1,1),(2,11,1,2),(3,12,1,3),(4,13,1,3),(5,14,1,3),(6,11,1,4),(7,11,4,1);
RESET search_path;