# SPDX-License-Identifier: GPL-3.0-or-later
"""The Store categories (#1006), read from src/ui-touch/StoreCategories.h.

The header is the one list: the firmware compiles it, and the site generator and the
catalog guard in scripts/deploy-apps.sh read it through here, so a category added in
one place and not the other fails the deploy instead of hiding apps.

load() -> [(cat_id, cat_name, [(sub_id, sub_name), ...]), ...] in display order.
"""
import os
import re

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
HEADER = os.path.join(ROOT, "src", "ui-touch", "StoreCategories.h")


def load(path=HEADER):
    src = open(path, encoding="utf-8").read()
    subs = {}
    for arr, body in re.findall(r"static const Sub (\w+)\[\] = \{(.*?)\n\};", src, re.S):
        subs[arr] = re.findall(r'\{\s*"([^"]+)",\s*"([^"]+)"\s*\}', body)
    body = re.search(r"static const Cat kCats\[\] = \{(.*?)\n\};", src, re.S).group(1)
    cats = []
    for cid, name, _short, arr in re.findall(r'\{\s*"([^"]+)",\s*"([^"]+)",\s*"([^"]+)",\s*(\w+),', body):
        cats.append((cid, name, subs[arr]))
    if not cats or any(not s for _, _, s in cats):
        raise SystemExit("store_categories: could not read the category table from %s" % path)
    return cats


def check_app(app, cats=None):
    """The problem with an apps.json entry's cat/sub, or None."""
    cats = cats or load()
    c, s = app.get("cat", ""), app.get("sub", "")
    for cid, _, subs in cats:
        if cid == c:
            if any(sid == s for sid, _ in subs):
                return None
            return "%s: sub %r is not a subcategory of %r" % (app.get("id"), s, c)
    return "%s: cat %r is not a Store category" % (app.get("id"), c)
