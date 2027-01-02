#!/usr/bin/env python3
"""Mirror public block lists for devices that can only fetch plain http.

For every entry in deploy/apps/spam/lists.json that has a "source" (an https address
kept by someone else), download it into deploy/apps/spam/lists/<id>.txt and point the
entry's "url" at that copy on the app-store host. Run it before scripts/deploy-apps.sh.
"""
import json, os, re, sys, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SPAM = os.path.join(ROOT, 'deploy', 'apps', 'spam')
HOST = 'http://firmware.wadamesh.com/apps/spam/lists/'
CAP = 32768

def main():
    path = os.path.join(SPAM, 'lists.json')
    cat = json.load(open(path, encoding='utf-8'))
    os.makedirs(os.path.join(SPAM, 'lists'), exist_ok=True)
    ok = True
    for e in cat.get('lists', []):
        src = e.get('source')
        if not src:
            continue
        if not re.fullmatch(r'[A-Za-z0-9]{1,11}', e.get('id', '')):
            print('skip (bad id):', e.get('id')); ok = False; continue
        try:
            req = urllib.request.Request(src, headers={'User-Agent': 'wadamesh-list-mirror'})
            data = urllib.request.urlopen(req, timeout=30).read()
        except Exception as ex:
            print('failed:', e['id'], ex); ok = False; continue
        text = data.decode('utf-8', 'replace')
        if '<html' in text[:600].lower():
            print('not a list (HTML):', e['id']); ok = False; continue
        lines = [l.strip() for l in text.splitlines()]
        keep = [l for l in lines if l and not l.startswith('#') and len(l) <= 120]
        body = '# mirror of %s\n' % src + ''.join(l + '\n' for l in keep)
        if len(body.encode('utf-8')) > CAP:
            print('too big for a device (%d B):' % len(body), e['id']); ok = False; continue
        open(os.path.join(SPAM, 'lists', e['id'] + '.txt'), 'w', encoding='utf-8').write(body)
        e['url'] = HOST + e['id'] + '.txt'
        print('mirrored %s: %d entries' % (e['id'], len(keep)))
    json.dump(cat, open(path, 'w', encoding='utf-8'), indent=2, ensure_ascii=False)
    open(path, 'a').write('\n')
    return 0 if ok else 1

if __name__ == '__main__':
    sys.exit(main())
