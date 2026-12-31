# Block lists

Devices subscribe to block lists in Settings > Blocking & spam, the way an ad blocker
subscribes to its lists. This folder is published with `scripts/deploy-apps.sh`.

- `list.txt`: the wadamesh community list (every device has it, on by default).
- `lists.json`: the public lists a device offers under "Add a list". Each entry has an
  `id` (letters and digits, at most 11), a `name` (at most 32 characters), an `http://`
  `url` and a `desc`. Devices fetch plain http only (no TLS on the radio).
- `lists/`: mirrors of public lists kept elsewhere. Give a `lists.json` entry a
  `"source"` with the original (https) address and run
  `python3 scripts/spam-lists-mirror.py`: it downloads each source into
  `lists/<id>.txt` and points the entry's `url` at the mirror.

## List format

Plain text, one entry per line, at most 32 KB after cleaning:

```
# comments start with #
free money          a word or phrase: hides messages containing it (whole words, any case)
crypto*             a trailing * matches the start of a word (crypto, cryptos, cryptobot)
name:Spam Bot 3000  a sender name: hides that sender only (exact, any case)
```

A message is also hidden when the sender's name contains a listed word or phrase.
Anyone can read what a list hides: on the device (tap the list, View entries) and at
the list's address.
