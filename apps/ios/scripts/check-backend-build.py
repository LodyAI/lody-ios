"""Reject stale insecure or mismatched native/runtime build configuration."""
import json
import os
from pathlib import Path
import plistlib


def validate(info, configuration):
    values = info['LodyBackends']
    origins = [values[key] for key in ['CONVEX_URL', 'CONVEX_SITE_URL', 'CF_WORKER_URL']]
    if 'LODY_MOBILE_STREAMS_URL' in values:
        origins.append(values['LODY_MOBILE_STREAMS_URL'])
    if any(not origin.startswith('https://') for origin in origins):
        raise ValueError('Backends require HTTPS in every configuration. Regenerate using public TLS origins.')
    posthog_host = values.get('POSTHOG_HOST', '')
    if posthog_host and not posthog_host.startswith('https://'):
        raise ValueError('POSTHOG_HOST requires HTTPS when configured.')


if __name__ == '__main__':
    root = Path(__file__).resolve().parents[1]
    info = plistlib.loads((root / '.generated/Lody/Info.plist').read_bytes())
    validate(info, os.environ.get('CONFIGURATION'))
    if info['LodyBackends'] != json.loads((root / '.generated/backend-config.json').read_text()):
        raise ValueError('Backend assets and native configuration differ. Run pnpm prebuild with the same environment.')
