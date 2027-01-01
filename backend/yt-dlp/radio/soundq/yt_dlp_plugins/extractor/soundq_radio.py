from yt_dlp.extractor.soundcloud import SoundcloudIE


class SoundQRadioIE(SoundcloudIE, plugin_name='soundq-radio'):
    """Report public visibility for a direct upload that plays in full."""

    def _extract_info_dict(self, info, full_title=None, secret_token=None, extract_flat=False):
        track = super()._extract_info_dict(info, full_title, secret_token, extract_flat)
        # MONETIZE is an ordinary full track with ads around it. SNIP is a short
        # sample of a subscriber track, and BLOCK does not play here at all.
        public = (info.get('sharing') == 'public' and info.get('policy') in ('ALLOW', 'MONETIZE')
                  and not secret_token and not info.get('secret_token'))
        track['availability'] = 'public' if public else None
        return track
