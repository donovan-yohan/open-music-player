from yt_dlp.extractor.soundcloud import SoundcloudIE


class SoundQRadioIE(SoundcloudIE, plugin_name='soundq-radio'):
    """Preserve explicit public visibility on a direct, unrestricted upload."""

    def _extract_info_dict(self, info, full_title=None, secret_token=None, extract_flat=False):
        track = super()._extract_info_dict(info, full_title, secret_token, extract_flat)
        public = (info.get('sharing') == 'public' and info.get('policy') == 'ALLOW'
                  and not secret_token and not info.get('secret_token'))
        # Visibility and the upload's original license are independent. The
        # server checks both on the selected recording before reading audio.
        track['availability'] = 'public' if public else None
        return track
