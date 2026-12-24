#!/usr/bin/env python3
"""Writes an AltStore / SideStore source (apps.json) for GitHub Pages.

Every GitHub release with a Tippwerk.ipa asset becomes a version (newest first). The release tag
is the version ("v0.4.0" -> "0.4.0") and must match the app's CFBundleShortVersionString.

Usage: scripts/make-altstore-source.py <owner/repo> <output dir> [releases.json]
Without releases.json it asks the GitHub API via `gh`.
"""
import json, os, shutil, subprocess, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ASSET = 'Tippwerk.ipa'


def main():
    repo, out = sys.argv[1], sys.argv[2]
    if len(sys.argv) > 3:
        releases = json.load(open(sys.argv[3]))
    else:
        releases = json.loads(subprocess.check_output(['gh', 'api', f'repos/{repo}/releases', '--paginate']))
    owner, name = repo.split('/')
    pages = f'https://{owner.lower()}.github.io/{name}'
    app_id = os.environ.get('APP_BUNDLE_ID', 'app.tippwerk')

    versions = []
    for r in releases:
        if r.get('draft'):
            continue
        asset = next((a for a in r.get('assets', []) if a['name'] == ASSET), None)
        if not asset:
            continue
        versions.append({
            'version': r['tag_name'].lstrip('v'),
            'date': r['published_at'],
            'localizedDescription': (r.get('body') or '').strip()[:4000] or r['tag_name'],
            'downloadURL': asset['browser_download_url'],
            'size': asset['size'],
            'minOSVersion': '17.0',
        })
    versions.sort(key=lambda v: v['date'], reverse=True)

    source = {
        'name': 'Tippwerk',
        'identifier': f'{app_id}.source',
        'subtitle': 'Offline keyboard for iOS',
        'description': 'Tippwerk: a keyboard for iOS that runs entirely on the device.',
        'website': f'https://github.com/{repo}',
        'iconURL': f'{pages}/icon.png',
        'tintColor': '#FF6A2B',
        'apps': [{
            'name': 'Tippwerk',
            'bundleIdentifier': app_id,
            'developerName': owner,
            'subtitle': 'Autocorrect, swipe and voice, all on the device',
            'localizedDescription': (
                'An iOS keyboard with autocorrect, suggestions, swipe typing, voice input and its own '
                'language model, all on the device. No networking code in the keyboard.'),
            'iconURL': f'{pages}/icon.png',
            'tintColor': '#FF6A2B',
            'category': 'utilities',
            'versions': versions,
            'appPermissions': {
                'entitlements': ['com.apple.security.application-groups'],
                'privacy': {},
            },
        }],
        'news': [],
    }

    os.makedirs(out, exist_ok=True)
    with open(os.path.join(out, 'apps.json'), 'w', encoding='utf-8') as f:
        json.dump(source, f, ensure_ascii=False, indent=2)
    shutil.copy(os.path.join(ROOT, 'App/Assets.xcassets/AppIcon.appiconset/AppIcon.png'), os.path.join(out, 'icon.png'))
    with open(os.path.join(out, 'index.html'), 'w', encoding='utf-8') as f:
        f.write(f'''<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>Tippwerk</title>
<body style="font-family:-apple-system,sans-serif;max-width:40em;margin:3em auto;padding:0 1em">
<img src="icon.png" width="96" style="border-radius:22px"><h1>Tippwerk</h1>
<p>A keyboard for iOS that runs entirely on the device.</p>
<p><a href="altstore://source?url={pages}/apps.json">Add to AltStore</a> ·
<a href="sidestore://source?url={pages}/apps.json">Add to SideStore</a></p>
<p>Source URL: <code>{pages}/apps.json</code></p>
<p><a href="https://github.com/{repo}">Code on GitHub</a></p>
</body>''')
    print(f'{len(versions)} versions -> {out}/apps.json ({pages}/apps.json)')


if __name__ == '__main__':
    main()
