"""Exercise the packaged yt-dlp CLI and SoundCloud track projection offline."""
import contextlib
import io
import json
from unittest.mock import patch

import yt_dlp
from yt_dlp.extractor.soundcloud import SoundcloudBaseIE
from yt_dlp.globals import plugin_dirs


# Use the API's track fields, not a hand-written extractor receipt. The pinned
# extractor normally drops `sharing` even though it preserves `license`.
plugins = '/usr/share/soundq/radio-plugins'
url = 'https://soundcloud.com/fixture/recording'
track = {
    'id': 7, 'title': 'Recording', 'duration': 31000, 'permalink_url': url,
    'license': 'cc-zero', 'sharing': 'public', 'policy': 'ALLOW',
    'media': {'transcodings': [{
        'preset': 'mp3_0_1', 'url': 'https://fixture.invalid/info',
        'format': {'protocol': 'progressive', 'mime_type': 'audio/mpeg'},
    }]},
}
media = {'url': 'https://media.sndcdn.com/fixture.mp3'}
output = io.StringIO()
with (patch.object(SoundcloudBaseIE, '_initialize_pre_login', lambda self: None),
      patch.object(SoundcloudBaseIE, '_CLIENT_ID', 'offline', create=True),
      patch.object(SoundcloudBaseIE, '_call_api', side_effect=[track, media]),
      patch.object(yt_dlp.YoutubeDL, 'urlopen', side_effect=AssertionError('unexpected network')),
      contextlib.redirect_stdout(output)):
    try:
        yt_dlp.main([
            '--ignore-config', '--no-plugin-dirs', '--plugin-dirs', plugins,
            '--no-cache-dir', '--no-cookies', '--use-extractors', 'soundcloud',
            '--no-check-formats', '--simulate', '--print',
            '%(.{extractor_key,id,webpage_url,duration,url,protocol,license,availability})j', '--', url,
        ])
    except SystemExit as exc:
        if exc.code:
            raise
    assert plugin_dirs.value == [plugins], 'ambient extractor directories enabled'
    result = json.loads(output.getvalue())
    assert result.get('availability') == 'public', 'lost explicit public sharing'
    assert result['extractor_key'] == 'Soundcloud' and result['id'] == '7'
    assert result['webpage_url'] == url and result['url'] == media['url']
    assert result['license'] == track['license'] and result['duration'] == 31
    with yt_dlp.YoutubeDL({'quiet': True}) as ydl:
        direct = ydl.get_info_extractor('Soundcloud')
        for changed in ({'sharing': 'private'}, {'sharing': None}, {'policy': 'SNIP'}, {'policy': None}):
            projected = direct._extract_info_dict(track | changed, extract_flat=True)
            assert projected.get('availability') != 'public', changed
        scoped = direct._extract_info_dict(track, secret_token='fixture', extract_flat=True)
        assert scoped.get('availability') != 'public'
        ordinary = direct._extract_info_dict(track | {'license': 'all-rights-reserved'}, extract_flat=True)
        assert ordinary['license'] == 'all-rights-reserved'
