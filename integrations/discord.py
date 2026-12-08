#!/usr/bin/env python3
"""Discord integration for drive-sync (Python standard library only).

  discord.py notify    run as a notifier: reads SYNC_EVENT and SYNC_* variables
  discord.py confirm   ask for confirmation; exit 0 = yes, 1 = no, 2 = no answer,
                       3 = could not ask, 4 = stopped
  discord.py test      check the settings: posts a message and waits 2 minutes for
                       your reaction (run with sudo, the settings file is root-only)

Settings (DISCORD_BOT_TOKEN, DISCORD_CHANNEL_ID, DISCORD_USER_ID) come from the
drive-sync env file: $DRIVE_SYNC_CONFIG, default /etc/drive-sync/drive-sync.env.
Everything goes out from this server over HTTPS; no open ports are needed.

One status message per run is posted when the run starts and is then edited
(checking, syncing NN%, result); edits do not ping. Anything that needs you
(confirmation, final result / safe to unplug) is a new message that @mentions you.
"""
import json
import os
import signal
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime

ENV_FILE = os.environ.get("DRIVE_SYNC_CONFIG", "/etc/drive-sync/drive-sync.env")
API = os.environ.get("DISCORD_API_BASE", "https://discord.com/api/v10")
USER_AGENT = "DiscordBot (drive-sync, 1.0)"
YES, NO = "✅", "❌"  # ✅ ❌
POLL_SECONDS = float(os.environ.get("DRIVE_SYNC_DISCORD_POLL_SECONDS", "10"))
MAX_LEN = 1900

EXIT_YES, EXIT_NO, EXIT_NO_ANSWER, EXIT_CANNOT_ASK, EXIT_STOPPED = 0, 1, 2, 3, 4


class DiscordError(Exception):
    pass


class NotConfigured(Exception):
    pass


# --- settings -------------------------------------------------------------------

def parse_env_value(raw):
    """Same rules as lib/config.sh: quoted value, or unquoted with optional # comment."""
    raw = raw.strip()
    for q in ('"', "'"):
        if raw.startswith(q) and q in raw[1:]:
            return raw[1:raw.index(q, 1)]
    return raw.split(" #", 1)[0].split("\t#", 1)[0].strip()


def load_settings():
    if not os.path.exists(ENV_FILE):
        raise NotConfigured(f"{ENV_FILE} does not exist")
    values = {}
    with open(ENV_FILE, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if line.startswith("export "):
                line = line[7:].lstrip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, value = line.split("=", 1)
            if key.strip().startswith("DISCORD_"):
                values[key.strip()] = parse_env_value(value)
    needed = ("DISCORD_BOT_TOKEN", "DISCORD_CHANNEL_ID", "DISCORD_USER_ID")
    missing = [k for k in needed if not values.get(k)]
    if missing:
        raise NotConfigured(f"{ENV_FILE} is missing: {', '.join(missing)}")
    return values


# --- Discord REST client --------------------------------------------------------------

class Discord:
    def __init__(self, token, channel_id):
        self.token = token
        self.channel = channel_id

    def _call(self, method, path, body=None, attempts=3):
        data = json.dumps(body).encode() if body is not None else None
        last_error = None
        for attempt in range(attempts):
            req = urllib.request.Request(API + path, data=data, method=method, headers={
                "Authorization": f"Bot {self.token}",
                "User-Agent": USER_AGENT,
                "Content-Type": "application/json",
            })
            try:
                with urllib.request.urlopen(req, timeout=15) as resp:
                    raw = resp.read()
                    return json.loads(raw) if raw else None
            except urllib.error.HTTPError as e:
                detail = e.read()[:300].decode("utf-8", "replace")
                if e.code == 429:  # rate limited: wait as told
                    try:
                        wait = float(json.loads(detail).get("retry_after", 2))
                    except ValueError:
                        wait = 2
                    time.sleep(min(wait, 30) + 0.5)
                    last_error = DiscordError(f"rate limited on {method} {path}")
                    continue
                if e.code >= 500 and attempt < attempts - 1:
                    time.sleep(3)
                    last_error = DiscordError(f"HTTP {e.code} on {method} {path}")
                    continue
                raise DiscordError(f"HTTP {e.code} on {method} {path}: {detail}") from None
            except (urllib.error.URLError, TimeoutError, OSError) as e:
                last_error = DiscordError(f"cannot reach Discord ({method} {path}): {e}")
                if attempt < attempts - 1:
                    time.sleep(3)
        raise last_error

    def post(self, content, mention_user=None):
        body = {"content": clip(content),
                "allowed_mentions": {"users": [mention_user]} if mention_user else {"parse": []}}
        return self._call("POST", f"/channels/{self.channel}/messages", body)["id"]

    def edit(self, message_id, content):
        self._call("PATCH", f"/channels/{self.channel}/messages/{message_id}",
                   {"content": clip(content), "allowed_mentions": {"parse": []}})

    def react(self, message_id, emoji):
        e = urllib.parse.quote(emoji)
        self._call("PUT", f"/channels/{self.channel}/messages/{message_id}/reactions/{e}/@me")

    def reacted(self, message_id, emoji, user_id):
        e = urllib.parse.quote(emoji)
        users = self._call("GET", f"/channels/{self.channel}/messages/{message_id}/reactions/{e}?limit=100")
        return any(u.get("id") == user_id for u in users or [])


# --- formatting -------------------------------------------------------------------

def clip(text):
    return text if len(text) <= MAX_LEN else text[:MAX_LEN - 3] + "..."


def env(name, default=""):
    return os.environ.get(name, default)


def env_int(name):
    try:
        return int(env(name, "0") or 0)
    except ValueError:
        return 0


def human_bytes(n):
    n = float(n)
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if n < 1000 or unit == "TB":
            return f"{n:.0f} {unit}" if unit == "B" else f"{n:.1f} {unit}"
        n /= 1000


def human_duration(seconds):
    seconds = int(seconds)
    h, rest = divmod(seconds, 3600)
    m, s = divmod(rest, 60)
    if h:
        return f"{h}h {m:02d}m"
    if m:
        return f"{m}m {s:02d}s"
    return f"{s}s"


def title():
    preview = " (preview)" if env("SYNC_MODE") == "dry-run" else ""
    return f"**drive-sync{preview}** · {env('SYNC_ACTIVE_LABEL')} → {env('SYNC_BACKUP_LABEL')}"


def plan_line():
    moved_dir = env("SYNC_DELETED_DIR_NAME", "_deleted")
    return (f"{env_int('SYNC_FILES_NEW')} new, {env_int('SYNC_FILES_CHANGED')} updated, "
            f"{env_int('SYNC_FILES_DELETED')} removed · {human_bytes(env_int('SYNC_COPY_BYTES'))} to copy · "
            f"{human_bytes(env_int('SYNC_MOVED_BYTES'))} to `{moved_dir}/`")


def applying_text(elapsed):
    """Status line for a run with nothing to copy (only moves and folder dates)."""
    moved = env_int("SYNC_FILES_CHANGED") + env_int("SYNC_FILES_DELETED")
    work = (f"moving {moved} file{'s' if moved != 1 else ''} into `{env('SYNC_DELETED_DIR_NAME', '_deleted')}/`, "
            if moved else "")
    running = f" · running {human_duration(elapsed)}" if elapsed else ""
    return f"⏳ Applying changes (nothing to copy): {work}updating folder dates{running}"


def started_at():
    return env("SYNC_STARTED")[11:16]  # HH:MM



def plan_sample(limit=10):
    """A few example paths that would be deleted (-) or overwritten (~)."""
    out = []
    try:
        with open(env("SYNC_PLAN_FILE"), encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.rstrip("\n")
                if line.startswith("*deleting"):
                    name = line[12:].split(" ", 1)[-1] if len(line) > 12 else ""
                    if name and not name.endswith("/"):
                        out.append(f"- {name}")
                elif line.startswith(">f") and not line.startswith(">f+++++++++"):
                    out.append(f"~ {line[12:].split(' ', 1)[-1]}")
                if len(out) >= limit:
                    break
    except OSError:
        pass
    return "\n".join(out).replace("```", "'''")


# --- notify ---------------------------------------------------------------------------

STATE_NAME = "discord-status-message"


def state_path():
    d = env("SYNC_STATE_DIR")
    return os.path.join(d, STATE_NAME) if d else None


def load_status_id():
    p = state_path()
    try:
        with open(p, encoding="utf-8") as f:
            return f.read().strip() or None
    except (OSError, TypeError):
        return None


def save_status_id(message_id):
    p = state_path()
    if p:
        with open(p, "w", encoding="utf-8") as f:
            f.write(message_id)


FINAL = {
    "SUCCESS": "✅ Sync passed",
    "WARNING": "⚠️ Sync finished with warnings",
    "DRY_RUN": "🔍 Preview finished, nothing changed",
    "ABORTED": "🛑 Sync cancelled, nothing changed",
    "FAILED": "❌ Sync FAILED",
}


def final_text():
    status = env("SYNC_STATUS")
    head = FINAL.get(status, f"drive-sync: {status}")
    if status == "SUCCESS" and env("SYNC_MESSAGE") == "No changes":
        head = "✅ No changes, backup already up to date"
    lines = [head, env("SYNC_MESSAGE"), f"Took {human_duration(env_int('SYNC_DURATION_SECONDS'))}."]
    safe = env("SYNC_SAFE_TO_UNPLUG")
    if safe == "yes":
        lines.append(f"🔌 **Safe to unplug** the {env('SYNC_ACTIVE_LABEL')}.")
    elif safe == "NO":
        lines.append(f"⚠️ **Do NOT unplug yet**: the {env('SYNC_ACTIVE_LABEL')} could not be unmounted.")
    return "\n".join(lines)


def notify(settings):
    dc = Discord(settings["DISCORD_BOT_TOKEN"], settings["DISCORD_CHANNEL_ID"])
    user = settings["DISCORD_USER_ID"]
    event = env("SYNC_EVENT")
    status_id = load_status_id()

    def update_status(body):
        nonlocal status_id
        text = f"{title()} · started {started_at()}\n{body}"
        if status_id:
            dc.edit(status_id, text)
        else:  # the "started" post failed earlier: start a new status message
            status_id = dc.post(text)
            save_status_id(status_id)

    if event == "started":
        status_id = dc.post(f"<@{user}> 🔌 {env('SYNC_ACTIVE_LABEL')} detected, sync starting.\n"
                            f"{title()} · started {started_at()}\n🔎 Checking for changes…", mention_user=user)
        save_status_id(status_id)
    elif event == "planned":
        update_status(f"🔎 Checked: {plan_line()}")
    elif event == "waiting_confirmation":
        update_status(f"{plan_line()}\n⏸️ Large change, waiting for your confirmation (see below).")
    elif event == "syncing":
        if env_int("SYNC_COPY_BYTES") == 0:
            update_status(f"{plan_line()}\n{applying_text(0)}")
        else:
            update_status(f"{plan_line()}\n⏳ Syncing… 0%")
    elif event == "progress":
        done, total = env_int("SYNC_PROGRESS_BYTES"), env_int("SYNC_PROGRESS_TOTAL_BYTES")
        elapsed = max(env_int("SYNC_PROGRESS_ELAPSED_SECONDS"), 1)
        if total == 0:  # nothing to copy: no meaningful percentage
            update_status(f"{plan_line()}\n{applying_text(elapsed)}")
            return 0
        rate = done / elapsed
        eta = f" · about {human_duration((total - done) / rate)} left" if rate > 0 and total > done else ""
        update_status(f"{plan_line()}\n⏳ Syncing… {env_int('SYNC_PROGRESS_PERCENT')}% · "
                      f"{human_bytes(done)} of {human_bytes(total)} · {human_bytes(rate)}/s{eta}")
    elif event == "finished":
        text = final_text()
        if status_id:
            dc.edit(status_id, f"{title()} · started {started_at()}\n{text.splitlines()[0]}")
        dc.post(f"<@{user}> {title()}\n{text}", mention_user=user)
    return 0


# --- confirm ----------------------------------------------------------------------------

def confirm(settings):
    dc = Discord(settings["DISCORD_BOT_TOKEN"], settings["DISCORD_CHANNEL_ID"])
    user = settings["DISCORD_USER_ID"]
    timeout = env_int("SYNC_CONFIRM_TIMEOUT_SECONDS") or 3 * 3600
    deadline = time.time() + timeout
    moved_dir = env("SYNC_DELETED_DIR_NAME", "_deleted")
    sample = plan_sample()

    text = (f"<@{user}> ⚠️ **Large change, confirm before syncing** {env('SYNC_ACTIVE_LABEL')} → "
            f"{env('SYNC_BACKUP_LABEL')}\n"
            f"Why: {env('SYNC_GUARD_REASON')}\n"
            f"• {env_int('SYNC_FILES_DELETED')} removed + {env_int('SYNC_FILES_CHANGED')} overwritten → "
            f"{human_bytes(env_int('SYNC_MOVED_BYTES'))} moves into `{moved_dir}/`\n"
            f"• {env_int('SYNC_FILES_NEW')} new · {human_bytes(env_int('SYNC_COPY_BYTES'))} to copy · "
            f"backup holds {env_int('SYNC_BACKUP_FILE_COUNT')} files\n")
    if sample:
        text += f"Examples (- removed, ~ overwritten):\n```\n{sample}\n```"
    text += (f"React {YES} to go ahead or {NO} to cancel. With no answer by "
             f"{datetime.fromtimestamp(deadline).strftime('%a %H:%M')}, the sync is cancelled and the drive unmounted.\n"
             f"Full list in the log on the server: `journalctl -u drive-sync`")

    try:
        msg = dc.post(text, mention_user=user)
        dc.react(msg, YES)
        dc.react(msg, NO)
    except DiscordError as e:
        print(f"discord confirm: could not ask: {e}", file=sys.stderr)
        return EXIT_CANNOT_ASK

    def close(outcome):
        try:
            dc.edit(msg, f"{text}\n**→ {outcome}**")
        except DiscordError as e:
            print(f"discord confirm: could not update message: {e}", file=sys.stderr)

    def stopped(*_):
        close("Stopped (the run ended, e.g. the drive was unplugged)")
        sys.exit(EXIT_STOPPED)

    signal.signal(signal.SIGTERM, stopped)

    while time.time() < deadline:
        time.sleep(POLL_SECONDS)
        try:
            if dc.reacted(msg, NO, user):  # "no" wins if both are set
                close(f"{NO} Cancelled by you. Nothing changed.")
                return EXIT_NO
            if dc.reacted(msg, YES, user):
                close(f"{YES} Approved, syncing.")
                return EXIT_YES
        except DiscordError as e:  # keep trying until the deadline
            print(f"discord confirm: poll failed: {e}", file=sys.stderr)
    close("⌛ No answer, cancelled. Nothing changed.")
    return EXIT_NO_ANSWER


# --- test ---------------------------------------------------------------------------

def test(settings):
    dc = Discord(settings["DISCORD_BOT_TOKEN"], settings["DISCORD_CHANNEL_ID"])
    user = settings["DISCORD_USER_ID"]
    msg = dc.post(f"<@{user}> drive-sync test: react {YES} within 2 minutes.", mention_user=user)
    print("Posted. Sending a message works.")
    dc.react(msg, YES)
    print("Added a reaction. Reactions work. Waiting for yours (2 minutes)...")
    end = time.time() + 120
    while time.time() < end:
        time.sleep(5)
        if dc.reacted(msg, YES, user):
            dc.edit(msg, f"drive-sync test: {YES} received, all good.")
            print("Got your reaction. Everything works.")
            return 0
    print("No reaction from DISCORD_USER_ID within 2 minutes. Check the user ID.")
    return 1


def main():
    action = sys.argv[1] if len(sys.argv) > 1 else ""
    if action not in ("notify", "confirm", "test"):
        print(__doc__, file=sys.stderr)
        return 64
    try:
        settings = load_settings()
    except NotConfigured as e:
        if action == "notify":
            return 0  # Discord not set up: silently do nothing
        print(f"discord {action}: not configured: {e}", file=sys.stderr)
        return EXIT_CANNOT_ASK
    except OSError as e:
        print(f"discord {action}: cannot read settings: {e}", file=sys.stderr)
        return EXIT_CANNOT_ASK
    try:
        return {"notify": notify, "confirm": confirm, "test": test}[action](settings)
    except DiscordError as e:
        print(f"discord {action}: {e}", file=sys.stderr)
        return EXIT_CANNOT_ASK if action == "confirm" else 1


if __name__ == "__main__":
    sys.exit(main())
