"""Exercise the Mac reader with generated, disposable files."""
import argparse
import json
import pathlib
import struct
import subprocess
import tempfile
import zipfile

HERE = pathlib.Path(__file__).resolve().parent
RUNNER = HERE.parents[1] / 'macos' / 'Runner'
LIBRARY = 'Takeout/YouTube and YouTube Music/music (library and uploads)/music library songs.csv'
HISTORY = 'Takeout/YouTube and YouTube Music/history/watch-history.json'
HTML = 'Takeout/YouTube and YouTube Music/history/watch-history.html'
CSV = 'Video ID,Song Title,Album Title,Artist Name\r\nxxx,Rain,Air,Circuit\r\n'
WATCH = json.dumps([{'title': 'Watched Video', 'titleUrl': 'https://www.youtube.com/watch?v=xxx',
                     'subtitles': [{'name': 'Artist'}], 'time': '2026-12-22T12:34:56Z'},
                    {'title': 'Searched for private things'}])

# Real spellings that resemble a domain, a link or hidden formatting.
ORDINARY_NAMES = ['will.i.am', 'Mr.Kitty', 'A.CHAL', 're:member', 'Music:Response', 'NieR:Automata', 'Spotify: Live Session',
                  '\u0645\u06cc\u200c\u062e\u0648\u0627\u0647\u0645', '\U0001f468\u200d\U0001f469\u200d\U0001f467']


def archive(path, rows):
    with zipfile.ZipFile(path, 'w', zipfile.ZIP_DEFLATED) as z:
        for name, contents in rows:
            z.writestr(name, contents)
    return path


def activity(video, music=True, time='Dec 21, 2026, 4:12:37\u202fPM EST'):
    source, host = ('YouTube Music', 'music') if music else ('YouTube', 'www')
    return ('<div class="outer-cell mdl-cell mdl-cell--12-col mdl-shadow--2dp"><div class="mdl-grid">'
            '<div class="header-cell mdl-cell mdl-cell--12-col"><p class="mdl-typography--title">'
            f'{source}<br></p></div>'
            '<div class="content-cell mdl-cell mdl-cell--6-col mdl-typography--body-1">'
            f'Watched\u00a0<a href="https://{host}.youtube.com/watch?v={video}">Sea &amp; Sky &#x1F30A;</a><br>'
            '<a href="https://www.youtube.com/channel/UC1234567890123456789012">A&#39;s &quot;B&quot; - Topic</a>'
            f'<br>{time}<br></div>'
            '<div class="content-cell mdl-cell mdl-cell--6-col mdl-typography--body-1 mdl-typography--text-right"></div>'
            '<div class="content-cell mdl-cell mdl-cell--12-col mdl-typography--caption">'
            '<b>Products:</b><br>&emsp;YouTube<br><b>Why is this here?</b><br>'
            '&emsp;This activity was saved to your Google Account because the following settings were on:'
            '&nbsp;YouTube watch history.&nbsp;You can control these settings &nbsp;'
            '<a href="https://example.org/">here</a>.</div></div></div>')


def page(*rows, padding=0):
    return ('<html><head><title>My Activity History</title><style type="text/css">' + ' ' * padding +
            '</style></head><body><div class="mdl-grid">' + ''.join(rows) + '</div></body></html>')


def html_checks(root, read):
    music = activity('new')
    saved = activity('xxx', music=False)
    duplicate = activity('new', time='Dec 21, 2026, 9:12:37 PM UTC')
    ignored = [activity('ordinary', music=False), music.replace('Watched', 'Searched for'),
               music.replace('music.youtube.com', 'music.youtube.com.invalid'),
               music.replace('new', 'new&amp;v=other'), music.replace('YouTube Music', 'Ads'),
               music.replace('YouTube<br><b>', 'Ads<br><b>'),
               music.replace('<b>Products:', '<b>Details:</b><br>&emsp;From Google Ads<br><b>Products:'),
               music.replace('&#39;', '&unrecognized;'), music.replace('&#39;', '&#0;'),
               music.replace('A&#39;s', '<i>extra markup</i>'), music.replace('2026,', '2029,'),
               music.replace('Dec 21', 'Feb 30'), music.replace('EST', 'XXX'),
               music.replace('www.youtube.com/channel/', 'private.invalid/channel/'),
               music.replace('YouTube watch history', 'Search history')]
    contents = page(saved, music, duplicate, activity('new', time='Dec 21, 2026, 9:12:38 PM GMT'),
                    *ignored, padding=150000)
    song = {'artist': 'A\'s "B"', 'title': 'Sea & Sky 🌊', 'weight': 32}
    expected = {'songs': [{'artist': 'Circuit', 'title': 'Rain', 'weight': 68}, song],
                'skipped': len(ignored), 'omitted': 0}
    zip_path = archive(root / 'history.zip', [(HTML, contents), ('Takeout/Drive/watch-history.html', contents),
                                              (LIBRARY, CSV)])
    assert json.loads(read(zip_path)) == expected, 'expected watched songs and boosted Library credit'
    assert read(zip_path, mode='cancel') == 'cancelled'
    loose = root / 'watch-history.html'
    loose.write_text('\ufeff' + contents)
    assert json.loads(read(loose)) == {'songs': [song], 'skipped': len(ignored) + 1, 'omitted': 0}
    assert read(archive(root / 'both.zip', [(HISTORY, WATCH), (HTML, contents)])) == 'conflict'
    assert read(zip_path, loose) == 'conflict'
    assert read(archive(root / 'foreign.zip', [('Takeout/Drive/watch-history.html', contents)])) == 'unreadable'
    for invalid in (contents[:-8], contents + contents, '<html>' + music + '</html>',
                    page('<!--' + music + '-->'), page('<script>' + music + '</script>'),
                    page(music[:-7]), page(music).replace('My Activity History', 'Search')):
        loose.write_text(invalid)
        assert read(loose) == 'unreadable'
    loose.write_bytes(page(music).encode().replace(b'Sea ', b'\xff'))
    assert read(loose) == 'unreadable'
    for oversized in (page(music, padding=1024 * 1024), page(music.replace('Sea ', 'a' * 65536))):
        loose.write_text(oversized)
        assert read(loose) == 'limit'
    # Split an entity and the record boundary across native stream chunks.
    literal = music.replace('&#x1F30A;', '🌊')
    for marker in ('&amp;', '</div></div></div>', '🌊', '</head><body>'):
        size = page(literal).encode().index(marker.encode())
        loose.write_text(page(literal, padding=65535 - size))
        assert json.loads(read(loose)) == {'songs': [dict(song, weight=28)], 'skipped': 0, 'omitted': 0}
    equivalent = ['Dec 21, 2026, 12:00:00 AM EDT', 'Dec 21, 2026, 4:00:00 AM UTC',
                  'Dec 21, 2026, 12:00:00 PM GMT+08:00', 'Dec 20, 2026, 8:00:00 PM PST']
    loose.write_text(page(*(activity('new', time=t) for t in equivalent)))
    assert json.loads(read(loose)) == {'songs': [dict(song, weight=28)], 'skipped': 0, 'omitted': 0}
    loose.write_text(page().replace('<style type="text/css"></style>', '') + '\n')
    assert json.loads(read(loose)) == {'songs': [], 'skipped': 0, 'omitted': 0}


def large_archive(path):
    # A real CRC-valid, stored 4 GiB entry, sparse on disk. Music lives past
    # the 32-bit offset and follows a ZIP64 member with unrelated contents.
    chunk = bytes(4 * 1024 * 1024)
    with path.open('w+b') as f:
        class Sparse:
            def __getattr__(self, key):
                return getattr(f, key)

            def write(self, data):
                if data is chunk:
                    f.seek(len(chunk), 1)
                    return len(chunk)
                return f.write(data)
        with zipfile.ZipFile(Sparse(), 'w') as z:
            with z.open('Takeout/Drive/large.bin', 'w', force_zip64=True) as dest:
                for _ in range(1024):
                    dest.write(chunk)
            z.writestr(HISTORY, WATCH, zipfile.ZIP_DEFLATED)
            z.writestr(LIBRARY, CSV)
    assert path.stat().st_size > 2**32 and path.stat().st_blocks * 512 < 1024**2
    print(f'ZIP64 logical length: {path.stat().st_size} bytes')


def spotify_checks(root, read, large):
    def result(*files):
        return read(*files, mode='spotify')

    def loose(name, data):
        path = root / (name + '.json')
        path.write_bytes(data if isinstance(data, bytes) else json.dumps(data).encode())
        return path

    def draft(*files):
        return json.loads(result(*files))

    uri = 'spotify:track:' + 'A1' * 11
    saved = dict(artist='İpek Σ', track='Café (Live)', uri=uri)
    library = {'albums': [{'misc': [True, None, 3.14]}] * 3000, 'tracks': [saved, saved],
               'other': 'ignored', 'episodes': [], 'shows': {'flag': True}}
    standard = dict(endTime='2026-12-01 01:00', artistName='Other', trackName='Private', msPlayed=30000)
    extended = dict(ts='2026-12-01T01:00:00Z', master_metadata_album_artist_name='ipek  σ',
                    master_metadata_track_name='Cafe\u0301 (live)', ms_played=30000, spotify_track_uri=uri,
                    skipped=None, incognito_mode=False, username='example', ip_addr='hidden',
                    episode_name=None, spotify_episode_uri=None, audiobook_uri=None)
    old = dict(extended, ts='2020-02-29T23:59:59Z', master_metadata_track_name='Old')
    recent = dict(extended, master_metadata_track_name='Recent')
    excluded = [dict(extended, master_metadata_track_name='Private', **fields) for fields in [
        dict(skipped=True), dict(skipped='false'), dict(skipped=0), dict(incognito_mode=True),
        dict(incognito_mode=None), dict(incognito_mode='false'), dict(private_session=True),
        dict(privateMode=True), dict(isSkipped=True), dict(is_skipped='false'), dict(showName='Podcast'),
        dict(media_type='episode'), dict(isLocal=True), dict(spotify_audiobook_chapter_uri='chapter'),
        dict(ms_played=29999), dict(ms_played=True), dict(ms_played=30000.0), dict(ms_played='30000'),
        dict(ts='2026-02-29T12:00:00Z'), dict(ts='2026-12-15T12:00:00.000000001Z'),
        dict(ts='2026-12-01T24:00:00Z'), dict(ts='2026-12-01T01:00:00'), dict(msPlayed=31000),
        dict(spotify_track_uri='spotify:local:x'), dict(spotify_track_uri=uri[:-1]),
        dict(spotify_track_uri='spotify:episode:' + 'A' * 22), dict(episode_name='Episode'),
        dict(audiobook_title='Book'), dict(master_metadata_album_artist_name='Unknown artist'),
        dict(master_metadata_album_artist_name=uri), dict(master_metadata_album_artist_name='a\nb'),
        dict(master_metadata_album_artist_name='https://example.org'),
        dict(master_metadata_album_artist_name='Hear SPOTIFY:album:123'), dict(master_metadata_album_artist_name='Get it at example.com')]]
    lib = loose('renamed', library)
    short = loose('standard', [standard])
    first = loose('part1', [extended, old, *excluded])
    second = loose('part2', [recent, dict(extended, ts='2026-12-01T01:00:00.000+00:00')])
    expected = {'songs': [dict(artist='İpek Σ', title='Café (Live)', weight=68),
                          dict(artist='ipek σ', title='Recent', weight=28),
                          dict(artist='ipek σ', title='Old', weight=24)],
                'skipped': len(excluded) + 3, 'omitted': 0}
    assert draft(short, first, second, lib) == draft(lib, second, first, short) == expected
    for name in ORDINARY_NAMES:
        named = draft(loose('named', [dict(extended, master_metadata_track_name=name, master_metadata_album_artist_name=name)]))
        assert [(s['artist'], s['title']) for s in named['songs']] == [(name, name)], name
    assert draft(lib) == dict(songs=[dict(expected['songs'][0], weight=60)], skipped=1, omitted=0)
    assert draft(short, short) == dict(songs=[dict(artist='Other', title='Private', weight=28)], skipped=1, omitted=0)
    assert draft(short, loose('private', excluded[:1])) == dict(songs=[], skipped=2, omitted=0)
    assert draft(loose('bad-time', [dict(standard, endTime='2026-12-01T01:00Z')]))['songs'] == []
    nanos = [dict(old, ts='2026-12-01T00:00:00.00000000' + str(n) + 'Z') for n in (1, 2, 2)]
    assert draft(loose('nanos', nanos))['songs'][0]['weight'] == 32
    alternate = loose('alternate', [dict(recent, master_metadata_track_name='RECENT', ts='2026-10-02T01:00:00Z')])
    assert draft(second, alternate) == draft(alternate, second)
    assert draft(second, alternate)['songs'][0] == dict(artist='ipek σ', title='RECENT', weight=32)
    assert result(short, loose('no-time', [dict(extended, ts=None)])) == 'unreadable'
    assert result(short, loose('no-play-time', [dict(extended, ms_played=True)])) == 'unreadable'
    assert result(short, loose('bad-stamp', [dict(extended, ts='invalid')])) == 'unreadable'
    assert result(short, loose('future', [dict(extended, ts='2026-12-16T00:00:00Z')])) == 'unreadable'
    assert result(short, loose('negative', [dict(extended, ms_played=-1)])) == 'unreadable'
    assert draft(loose('no-user', [dict(recent, username=None)]))['songs'] == expected['songs'][1:2]
    assert result(short, loose('blank-account', [dict(extended, username=' ')])) == 'unreadable'
    assert draft(archive(root / 'empty.zip', [('YourLibrary.json', b'{"tracks":[]}'),
                       ('StreamingHistory_music_0.json', short.read_bytes()), ('endsong_2.json', b'[]')])) == draft(short)
    assert result(archive(root / 'wrong-shape.zip', [('YourLibrary.json', b'[]')]), short) == 'unreadable'
    assert result(first, loose('mixed-account', [extended, {'ts': 'bad', 'username': 'second'}])) == 'conflict'

    folder = 'Spotify Extended Streaming History/'
    entries = [('MyData/YourLibrary.json', lib.read_bytes()), ('Spotify Account Data/StreamingHistory_music_0.json', short.read_bytes()),
               (folder + 'Streaming_History_Audio_2020-2026_0.json', first.read_bytes()), ('endsong_1.json', second.read_bytes())]
    ignored = ['/YourLibrary.json', 'MyData//YourLibrary.json', 'MyData/../YourLibrary.json', 'MyData/Sub/YourLibrary.json',
               'Drive/YourLibrary.json', '../YourLibrary.json', 'MyData\\YourLibrary.json', 'StreamingHistory_podcast_0.json',
               'Streaming_History_Video_2026.json', 'Playlist1.json', 'SearchQueries.json', 'Userdata.json']
    z = archive(root / 'spotify.zip', entries + [(name, b'!') for name in ignored])
    assert draft(z) == expected
    assert draft(archive(root / 'a.zip', entries[:2]), archive(root / 'b.zip', entries[2:])) == expected
    for name in ['Streaming_History_Audio_0.json', 'Streaming_History_Audio_2026.json', 'MYDATA/ENDSONG_10.JSON']:
        assert draft(archive(root / 'audio.zip', [(name, first.read_bytes())])) == draft(first)
    assert draft(archive(root / 'legacy.zip', [('StreamingHistory0.json', short.read_bytes())])) == draft(short)
    assert result(z, lib) == 'conflict'
    assert result(first, loose('account', [dict(old, username='second', skipped=True)])) == 'conflict'
    assert result(short, archive(root / 'wrong.zip', [('endsong_1.json', short.read_bytes())])) == 'unreadable'
    data = bytearray(z.read_bytes())
    struct.pack_into('<I', data, data.index(b'PK\x01\x02') + 16, 1)
    z.write_bytes(data)
    assert result(z) == 'unreadable'

    encoded = json.dumps(extended).encode()
    for bad in [b'[]', b'{}', b'[{"artist":"A","title":"B"}]', b'[', b'[' + encoded + b',]',
                short.read_bytes() + b'{}', b'[' + encoded[:-1] + b',"skipp\\u0065d":false}]',
                b'[' + encoded[:-1] + b',"unknown":"\xff"}]', b'{"tracks":[],"tracks":[]}',
                b'[' + encoded[:-1] + b',"extra":01}]', [standard, extended]]:
        assert result(short, loose('bad', bad)) == 'unreadable'
    assert result(*([short] * 65)) == 'limit'
    assert result(loose('long', [dict(standard, unrelated='x' * 4097)])) == 'limit'
    assert result(loose('deep', b'[' * 22 + b']' * 22)) == 'limit'
    huge = loose('huge', b'')
    with huge.open('wb') as f:
        f.truncate(512 * 1024**2)
    assert result(short, huge) == 'limit'
    many = loose('many', {'tracks': [dict(saved, track=f'Song {i:04}') for i in range(4000)]})
    assert read(many, mode='spotify-cancel') == 'cancelled'
    capped = draft(many)
    assert len(capped['songs']) == 2048 and capped['omitted'] == 1952 and capped['songs'][-1]['title'] == 'Song 2047'
    if large:
        million = loose('million', b'[' + b'{},' * 999999 + short.read_bytes()[1:])
        assert draft(million) == dict(draft(short), skipped=999999)
        assert result(short, million) == 'limit'
        unique = loose('unique', {'tracks': [dict(saved, track=f'Song {i}') for i in range(100000)]})
        assert draft(unique)['omitted'] == 100000 - 2048
        assert result(unique, short) == 'limit'
        print('Spotify million-row and 100k candidate boundaries passed')
    print('Spotify selection, privacy, ranking and archive checks passed')


def run(root, large):
    compiler = ['swiftc', '-swift-version', '5', '-O', RUNNER / 'TakeoutRecords.swift',
                RUNNER / 'TakeoutInput.swift', RUNNER / 'TakeoutHistoryHTML.swift']
    records = root / 'records_test'
    subprocess.run([*compiler, HERE / 'takeout' / 'TakeoutRecordsTests.swift', '-o', records], check=True)
    subprocess.run([records], check=True, timeout=120)
    binary = root / 'takeout_test'
    subprocess.run([*compiler, RUNNER / 'SpotifyInput.swift', HERE / 'TakeoutInputChecks.swift', '-o', binary], check=True)

    def read(*paths, mode='read'):
        return subprocess.check_output([binary, mode, *paths], timeout=30, text=True).strip()

    html_checks(root, read)
    spotify_checks(root, read, large)
    expected = {'songs': [{'artist': 'Circuit', 'title': 'Rain', 'weight': 68}],
                'skipped': 1, 'omitted': 0}
    other = ('Takeout/Drive/music library songs.csv', CSV.replace('Rain', 'Private'))
    cases = [(HISTORY, WATCH), other, (LIBRARY, CSV)]
    zip_path = archive(root / 'export.zip', cases)
    assert json.loads(read(zip_path)) == expected
    assert read(zip_path, mode='cancel') == 'cancelled'
    first = archive(root / 'first.zip', cases[:2])
    second = archive(root / 'second.zip', cases[2:])
    assert json.loads(read(first, second)) == expected
    assert read(second, zip_path) == 'conflict'
    assert read(archive(root / 'double.zip', cases + [('history.json', WATCH)])) == 'conflict'
    assert read(archive(root / 'other.zip', [other])) == 'unreadable'
    loose = root / 'my songs.csv'
    loose.write_text(CSV)
    history = root / 'my history.json'
    history.write_text(WATCH)
    assert json.loads(read(history, loose)) == expected
    bad = root / 'broken.zip'
    original = zip_path.read_bytes()
    bad.write_bytes(original[:-4])
    assert read(bad) == 'unreadable'
    for offset in [16, 20, 24, 42]:
        data = bytearray(original)
        at = data.rindex(b'PK\x01\x02')
        struct.pack_into('<I', data, at + offset, 1)
        bad.write_bytes(data)
        assert read(bad) == 'unreadable'
    data = original.replace(LIBRARY.encode(), b'X' * len(LIBRARY), 1)
    bad.write_bytes(data)
    assert read(bad) == 'unreadable'
    # An oversized loose document fails before parsing.
    with loose.open('wb') as f:
        f.truncate(513 * 1024**2)
    assert read(loose) == 'limit'
    if large:
        large_archive(zip_path)
        assert json.loads(read(zip_path)) == expected
    print('Takeout archive and document checks passed')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--large', action='store_true', help='include sparse 4 GiB ZIP64 case')
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as directory:
        run(pathlib.Path(directory), args.large)
