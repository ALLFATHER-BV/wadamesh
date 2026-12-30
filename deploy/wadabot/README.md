# WADABOT

The wadamesh Discord helper. Runs on the wadamesh VPS as the `wadabot` systemd service
(`scripts/deploy-wadabot.sh`).

| Command | What it does |
|---|---|
| reactions on the opt-in message | 🧪 Test builds / 📦 Stable releases roles, removed again with the reaction |
| `/notify` | the same as buttons, only visible to whoever asked |
| `/docs topic` | a link into the user guide; the topics come from the live guide |
| `/faq question` | an answer from `faq.json` |
| `/flash` | how to install |
| `/bug` | a form that opens a post in the wadamesh `#bug-reports` forum |
| `/optin-post` | (Manage Server) posts the opt-in message in the current channel and pins it |

Release announcements are posted from the release flow with `~/.claude/tools/wadabot.py`,
which pings only the release role, never @everyone.

## Permissions WADABOT needs on the server

Manage Roles (it creates the two release roles itself, below its own role), View Channels,
Send Messages, Send Messages in Threads and Create Posts in `#bug-reports`, Add Reactions,
Read Message History, Pin Messages (or Manage Messages) where the opt-in message lives,
Use Application Commands. Gateway intents: Guilds and Guild Message Reactions only; it
needs no privileged intent (no message content, no member list).

## Editing

`faq.json` and `config.json` are plain data: edit, deploy, done. The token lives in
`/etc/wadabot.env` on the host (root only), never in this repo.
