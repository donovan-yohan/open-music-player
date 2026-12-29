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
CSV = 'Video ID,Song Title,Album Title,Artist Name\r\nxxx,Rain,Air,Circuit\r\n'
WATCH = json.dumps([{'title': 'Watched Video', 'titleUrl': 'https://www.youtube.com/watch?v=xxx',
                     'subtitles': [{'name': 'Artist'}], 'time': '2026-12-22T12:34:56Z'},
                    {'title': 'Searched for private things'}])


def archive(path, rows):
    with zipfile.ZipFile(path, 'w', zipfile.ZIP_DEFLATED) as z:
        for name, contents in rows:
            z.writestr(name, contents)
    return path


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


def run(root, large):
    records = root / 'records_test'
    subprocess.run(['swiftc', '-swift-version', '5', '-O', RUNNER / 'TakeoutRecords.swift',
                    HERE / 'takeout' / 'TakeoutRecordsTests.swift', '-o', records], check=True)
    subprocess.run([records], check=True, timeout=120)
    binary = root / 'takeout_test'
    subprocess.run(['swiftc', '-swift-version', '5', '-O', RUNNER / 'TakeoutRecords.swift',
                    RUNNER / 'TakeoutInput.swift', HERE / 'TakeoutInputChecks.swift', '-o', binary],
                   check=True)

    def read(*paths, mode='read'):
        return subprocess.check_output([binary, mode, *paths], timeout=30, text=True).strip()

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
