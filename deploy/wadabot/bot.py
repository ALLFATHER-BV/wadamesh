#!/usr/bin/env python3
"""WADABOT: the wadamesh Discord helper.

  Release pings   members opt in to the "Test builds" and "Stable releases" roles by
                  reacting on the pinned opt-in message (or with /notify), and opt out by
                  removing the reaction. Release announcements ping those roles.
  /docs topic     a link into the user guide, with the guide's sections as autocomplete
  /faq question   a short answer from faq.json and where to read more
  /flash          how to install
  /bug            a form that opens a post in the wadamesh #bug-reports forum
  /notify         buttons to switch the release pings on and off
  /optin-post     (Manage Server only) posts the opt-in message and remembers it
  @WADABOT        from someone in config "boss_ids": a cheerful acknowledgement from
                  boss_replies.json (never one of the last 10)

Config: config.json next to this file (no secrets). Token: $WADABOT_TOKEN.
State (the opt-in message id): state.json next to this file.
Intents: guilds, guild reactions and guild messages (to see an @mention); no message
content, no member list.
"""
import asyncio, html, json, os, random, re, time, urllib.request

import discord
from discord import app_commands

HERE = os.path.dirname(os.path.abspath(__file__))
CFG = json.load(open(os.path.join(HERE, "config.json"), encoding="utf-8"))
FAQ = json.load(open(os.path.join(HERE, "faq.json"), encoding="utf-8"))
BOSS_REPLIES = json.load(open(os.path.join(HERE, "boss_replies.json"), encoding="utf-8"))
BOSS_IDS = {int(x) for x in CFG.get("boss_ids", [])}
STATE_PATH = os.path.join(HERE, "state.json")
GUILD = discord.Object(id=int(CFG["guild"]))
DOCS_URL = CFG.get("docs_url", "https://wadamesh.com/docs.html")


def load_state():
    try:
        return json.load(open(STATE_PATH, encoding="utf-8"))
    except Exception:
        return {}


def save_state(s):
    tmp = STATE_PATH + ".tmp"
    json.dump(s, open(tmp, "w", encoding="utf-8"), indent=2)
    os.replace(tmp, STATE_PATH)


STATE = load_state()

# ---- the user guide's sections, for /docs ------------------------------------
DOCS = {}          # id -> title
DOCS_AT = 0


def refresh_docs():
    """Section ids and titles from the live guide (cached 6 h; the old list on failure)."""
    global DOCS, DOCS_AT
    if DOCS and time.time() - DOCS_AT < 6 * 3600:
        return
    try:
        req = urllib.request.Request(DOCS_URL, headers={"User-Agent": "wadabot/1.0"})
        page = urllib.request.urlopen(req, timeout=10).read().decode("utf-8", "replace")
        found = {}
        for m in re.finditer(r'<section[^>]*\bid="([^"]+)"[^>]*>(.*?)</h2>', page, re.S):
            title = re.sub(r"<[^>]+>", " ", m.group(2).split("<h2", 1)[-1])
            title = html.unescape(re.sub(r"\s+", " ", title)).strip(" >")
            title = re.sub(r"\bbeta_\d+\b", "", title).strip()
            if title:
                found[m.group(1)] = title[:90]
        if found:
            DOCS, DOCS_AT = found, time.time()
    except Exception as e:
        print("docs refresh failed:", e)


# ---- the bot -------------------------------------------------------------------
intents = discord.Intents.none()
intents.guilds = True
intents.guild_reactions = True
intents.guild_messages = True   # to see a direct @mention; the text itself is not needed


class Wadabot(discord.Client):
    def __init__(self):
        super().__init__(intents=intents)
        self.tree = app_commands.CommandTree(self)

    async def setup_hook(self):
        self.add_view(NotifyView())                  # the buttons keep working after a restart
        self.tree.copy_global_to(guild=GUILD)
        await self.tree.sync(guild=GUILD)
        await asyncio.get_running_loop().run_in_executor(None, refresh_docs)

    async def on_ready(self):
        print("wadabot ready as", self.user)
        guild = self.get_guild(GUILD.id)
        if guild:
            for r in roles_cfg():          # the release-ping roles, made once (below WADABOT's own role)
                if not role_by_name(guild, r["role"]):
                    try:
                        await guild.create_role(name=r["role"], mentionable=False, reason="release pings")
                        print("created role", r["role"])
                    except discord.Forbidden:
                        print("cannot create role %s: WADABOT needs Manage Roles" % r["role"])


bot = Wadabot()


def role_by_name(guild, name):
    return discord.utils.get(guild.roles, name=name)


def roles_cfg():
    return CFG["release_roles"]     # [{"emoji": "🧪", "role": "Test builds", "label": ...}, ...]


async def set_role(member, role_name, on):
    role = role_by_name(member.guild, role_name)
    if not role:
        return "no role"
    try:
        if on and role not in member.roles:
            await member.add_roles(role, reason="release pings opt-in")
        elif not on and role in member.roles:
            await member.remove_roles(role, reason="release pings opt-out")
        return "ok"
    except discord.Forbidden:
        return "forbidden"


# ---- @WADABOT from the boss ------------------------------------------------------
_boss_recent = []      # the last 10 replies, never repeated
_boss_last_at = 0.0


@bot.event
async def on_message(m: discord.Message):
    global _boss_last_at
    if m.author.bot or m.author.id not in BOSS_IDS:
        return
    me = m.guild.me if m.guild else None
    to_me = any(u.id == bot.user.id for u in m.mentions) or bool(
        me and any(r.managed and r in me.roles for r in m.role_mentions))   # "@WADABOT" picked as the role
    if not to_me:
        return
    if m.mention_everyone or time.time() - _boss_last_at < 2:
        return
    _boss_last_at = time.time()
    pick = random.choice([r for r in BOSS_REPLIES if r not in _boss_recent] or BOSS_REPLIES)
    _boss_recent.append(pick)
    del _boss_recent[:-10]
    try:
        await m.reply(pick, mention_author=False)
    except discord.HTTPException as e:
        print("boss reply failed:", e)


# ---- reaction roles ------------------------------------------------------------
@bot.event
async def on_raw_reaction_add(p: discord.RawReactionActionEvent):
    if str(p.message_id) != str(STATE.get("optin_message")) or p.user_id == bot.user.id:
        return
    for r in roles_cfg():
        if str(p.emoji) == r["emoji"] and p.member:
            print("opt in", p.member.id, r["role"], await set_role(p.member, r["role"], True))


@bot.event
async def on_raw_reaction_remove(p: discord.RawReactionActionEvent):
    if str(p.message_id) != str(STATE.get("optin_message")):
        return
    guild = bot.get_guild(p.guild_id)
    if not guild:
        return
    try:
        member = guild.get_member(p.user_id) or await guild.fetch_member(p.user_id)
    except discord.NotFound:
        return
    for r in roles_cfg():
        if str(p.emoji) == r["emoji"]:
            print("opt out", member.id, r["role"], await set_role(member, r["role"], False))


# ---- /notify buttons -----------------------------------------------------------
class NotifyButton(discord.ui.Button):
    def __init__(self, r):
        super().__init__(label=r["label"], emoji=r["emoji"], style=discord.ButtonStyle.secondary,
                         custom_id="wadabot:notify:" + r["role"])
        self.role_name = r["role"]

    async def callback(self, it: discord.Interaction):
        role = role_by_name(it.guild, self.role_name)
        if not role:
            return await it.response.send_message("That role does not exist yet.", ephemeral=True)
        on = role not in it.user.roles
        res = await set_role(it.user, self.role_name, on)
        if res != "ok":
            return await it.response.send_message("I could not change your roles (missing permission).", ephemeral=True)
        await it.response.send_message(
            ("You will be pinged for **%s**." if on else "No more pings for **%s**.") % self.role_name, ephemeral=True)


class NotifyView(discord.ui.View):
    def __init__(self):
        super().__init__(timeout=None)
        for r in roles_cfg():
            self.add_item(NotifyButton(r))


@bot.tree.command(name="notify", description="Get pinged when a new WADAMESH build is released, or stop")
async def notify(it: discord.Interaction):
    await it.response.send_message("Tap to switch a ping on or off:", view=NotifyView(), ephemeral=True)


@bot.tree.command(name="optin-post", description="Post the release-ping opt-in message here (admins)")
@app_commands.default_permissions(manage_guild=True)
async def optin_post(it: discord.Interaction):
    lines = [CFG.get("optin_text", "**Release pings.** React to get pinged when a new build is out:"), ""]
    for r in roles_cfg():
        lines.append("%s  %s" % (r["emoji"], r["description"]))
    lines += ["", "Remove your reaction to stop. `/notify` does the same with buttons."]
    await it.response.send_message("Posting it.", ephemeral=True)
    msg = await it.channel.send("\n".join(lines), view=NotifyView())
    for r in roles_cfg():
        await msg.add_reaction(r["emoji"])
    STATE["optin_message"] = str(msg.id)
    STATE["optin_channel"] = str(msg.channel.id)
    save_state(STATE)
    try:
        await msg.pin(reason="release pings opt-in")
    except discord.Forbidden:
        pass


# ---- /docs /faq /flash -----------------------------------------------------------
async def docs_complete(it: discord.Interaction, current: str):
    await asyncio.get_running_loop().run_in_executor(None, refresh_docs)
    cur = current.lower()
    hits = [(t, i) for i, t in DOCS.items() if cur in t.lower() or cur in i]
    return [app_commands.Choice(name=t, value=i) for t, i in hits[:25]]


@bot.tree.command(name="docs", description="A link into the WADAMESH user guide")
@app_commands.describe(topic="Start typing: map, chats, lock, apps, companion...")
@app_commands.autocomplete(topic=docs_complete)
async def docs(it: discord.Interaction, topic: str = ""):
    await asyncio.get_running_loop().run_in_executor(None, refresh_docs)
    if topic and topic in DOCS:
        return await it.response.send_message("**%s** in the user guide: <%s#%s>" % (DOCS[topic], DOCS_URL, topic))
    if topic:
        t = topic.lower()
        for i, title in DOCS.items():
            if t in title.lower():
                return await it.response.send_message("**%s** in the user guide: <%s#%s>" % (title, DOCS_URL, i))
    await it.response.send_message("The user guide, every screen explained: <%s>" % DOCS_URL)


def faq_match(q):
    """The entry autocomplete picked (its id), else the one whose longest keyword the
    question contains ("apps" is the Store entry, not the phone app's "app")."""
    q = q.lower().strip()
    for f in FAQ:
        if q == f["id"]:
            return f
    best, best_len = None, 0
    for f in FAQ:
        for k in f.get("keys", []) + [f["q"].lower()]:
            if (k in q or (len(q) >= 4 and q in k)) and len(k) > best_len:
                best, best_len = f, len(k)
    return best


async def faq_complete(it: discord.Interaction, current: str):
    cur = current.lower()
    hits = [f for f in FAQ if not cur or cur in f["q"].lower() or any(cur in k for k in f.get("keys", []))]
    return [app_commands.Choice(name=f["q"][:100], value=f["id"]) for f in hits[:25]]


@bot.tree.command(name="faq", description="Answers to the questions people ask most")
@app_commands.describe(question="Start typing: install, beta, SD card, phone app, battery...")
@app_commands.autocomplete(question=faq_complete)
async def faq(it: discord.Interaction, question: str):
    f = faq_match(question)
    if not f:
        return await it.response.send_message(
            "No FAQ entry for that yet. The user guide covers every screen: <%s>, or ask here." % DOCS_URL, ephemeral=True)
    text = "**%s**\n%s" % (f["q"], f["a"])
    if f.get("link"):
        text += "\nMore: <%s>" % f["link"]
    await it.response.send_message(text)


@bot.tree.command(name="flash", description="How to install WADAMESH")
async def flash(it: discord.Interaction):
    await it.response.send_message(CFG["flash_text"])


# ---- /bug ------------------------------------------------------------------------
class BugForm(discord.ui.Modal, title="Report a WADAMESH bug"):
    board = discord.ui.TextInput(label="Board", placeholder="LilyGo T-Deck Plus, Heltec V4, ThinkNode M9...", max_length=60)
    build = discord.ui.TextInput(label="Build (Settings > About)", placeholder="beta_117", max_length=40)
    what = discord.ui.TextInput(label="What happened", style=discord.TextStyle.paragraph, max_length=1500)
    steps = discord.ui.TextInput(label="How to make it happen again", style=discord.TextStyle.paragraph,
                                 required=False, max_length=1000)

    async def on_submit(self, it: discord.Interaction):
        forum = it.guild.get_channel(int(CFG["bug_forum"]))
        if not isinstance(forum, discord.ForumChannel):
            return await it.response.send_message("The bug forum is not reachable for me right now.", ephemeral=True)
        first = str(self.what).strip().split("\n", 1)[0]
        title = ("[%s] %s" % (str(self.board).strip(), first))[:95]
        body = ("**Board:** %s\n**Build:** %s\n**Reported by:** %s\n\n**What happened**\n%s"
                % (self.board, self.build, it.user.mention, self.what))
        if str(self.steps).strip():
            body += "\n\n**How to make it happen again**\n%s" % self.steps
        body += ("\n\n*If the device restarted after a crash, it offers to save `wadamesh-crash.elf.gz`: "
                 "attach that file here. It is what lets the bug be found.*")
        try:
            post = await forum.create_thread(name=title, content=body[:2000],
                                             allowed_mentions=discord.AllowedMentions(users=[it.user]))
        except discord.Forbidden:
            return await it.response.send_message("I am not allowed to post in the bug forum.", ephemeral=True)
        await it.response.send_message("Thanks, logged: %s" % post.thread.jump_url, ephemeral=True)


@bot.tree.command(name="bug", description="Report a bug in WADAMESH")
async def bug(it: discord.Interaction):
    await it.response.send_modal(BugForm())


if __name__ == "__main__":
    tok = os.environ.get("WADABOT_TOKEN")
    if not tok:
        raise SystemExit("set WADABOT_TOKEN")
    bot.run(tok)
