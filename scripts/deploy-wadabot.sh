#!/usr/bin/env bash
# Deploy WADABOT (deploy/wadabot/) to the wadamesh VPS as a systemd service.
#
#   WADAMESH_VPS=user@host scripts/deploy-wadabot.sh            # deploy / update + restart
#   WADAMESH_VPS=user@host scripts/deploy-wadabot.sh --status   # service state + recent log
#
# The bot token is NOT in the repo. On the first deploy (no /etc/wadabot.env on the host)
# it is read from ~/.claude/tools/discord.json here and sent over ssh's stdin, so it never
# appears in a command line or a log. state.json (the opt-in message id) stays on the host.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="${WADAMESH_VPS:?set WADAMESH_VPS=user@host}"
KEY=(); [ -n "${WADAMESH_SSH_KEY:-}" ] && KEY=(-i "$WADAMESH_SSH_KEY")   # optional: a key the agent does not hold
SSH=(ssh "${KEY[@]}" -o ControlMaster=auto -o "ControlPath=/tmp/cm-%h-%p" -o ControlPersist=120 "$DEST")

if [ "${1:-}" = "--status" ]; then
  "${SSH[@]}" 'systemctl --no-pager status wadabot | head -12; journalctl -u wadabot --no-pager -n 30'
  exit 0
fi

"${SSH[@]}" 'id wadabot >/dev/null 2>&1 || useradd --system --home /srv/wadabot --shell /usr/sbin/nologin wadabot; mkdir -p /srv/wadabot'
rsync -a --delete --exclude 'state.json' --exclude 'venv/' --exclude '__pycache__/' \
  -e "ssh ${KEY[*]} -o ControlMaster=auto -o ControlPath=/tmp/cm-%h-%p -o ControlPersist=120" \
  "$ROOT/deploy/wadabot/" "$DEST:/srv/wadabot/"
if ! "${SSH[@]}" 'test -s /etc/wadabot.env'; then
  python3 -c 'import json,os;print("WADABOT_TOKEN="+json.load(open(os.path.expanduser("~/.claude/tools/discord.json")))["token"])' \
    | "${SSH[@]}" 'umask 077; cat > /etc/wadabot.env; chmod 600 /etc/wadabot.env'
  echo "token installed in /etc/wadabot.env (root only)"
fi
"${SSH[@]}" 'set -e
  cd /srv/wadabot
  command -v python3 >/dev/null || { apt-get update -qq && apt-get install -y -qq python3; }
  python3 -c "import venv, ensurepip" 2>/dev/null || apt-get install -y -qq python3-venv
  [ -x venv/bin/python ] || python3 -m venv venv
  venv/bin/pip install -q --upgrade pip >/dev/null
  venv/bin/pip install -q -r requirements.txt
  chown -R wadabot:wadabot /srv/wadabot
  install -m 644 wadabot.service /etc/systemd/system/wadabot.service
  systemctl daemon-reload
  systemctl enable -q wadabot
  systemctl restart wadabot
  sleep 6
  systemctl is-active wadabot
  journalctl -u wadabot --no-pager -n 8'
