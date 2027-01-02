# WinMac by sahib453 and the WinMac contributors, https://github.com/sahib453/WinMac. GPL-3.0-or-later, credit required: see NOTICE.
"""Keeps issues and pull requests free of game pictures and restricted text (.github/workflows/moderate.yml).

In posts by anyone but the repository's owner and bots:
- pictures and videos are cut out of the text;
- a comment with restricted text is deleted, for good;
- restricted text in an issue or pull request, which cannot be deleted, is cut out of its title and text.

Restricted text: the words in MODERATION_WORDS (a repository secret, split by commas or lines), a retail version number
of the game, a 64-digit hash, and a link to a GitHub repository that is neither WinMac, nor a fork of it, nor named in
this repository's own files (its dependencies). The run's log is public, so it names a post and a reason, never the text.

  moderate.py event                                  the post in GITHUB_EVENT_PATH
  moderate.py sweep --since <ISO time> [--only hourly] [--apply]
        posts changed since then; lists only, without --apply. hourly: what no event covers (see hourly())
"""
import argparse
import json
import os
import re
import subprocess
import sys

# Pull requests from before the clean-up started are left as they are.
STARTED = "2026-12-27T17:42:00Z"
MEDIA_TEXT = "[image or video removed]"
CUT_TEXT = "[removed]"
ATTR = r"""(?:"[^"]*"|'[^']*'|[^'">])*"""
MEDIA = re.compile(
    r"!\[[^\]]*\]\([^)\n]*\)"
    rf"|<video\b{ATTR}>(?:.*?</video\s*>)?"
    rf"|<(?:img|source)\b{ATTR}>"
    r"|https?://(?:github\.com/user-attachments/assets/"
    r"|github\.com/[\w.-]+/[\w.-]+/assets/"
    r"|(?:private-)?user-images\.githubusercontent\.com/)[^\s)>\"'\]]+"
    r"|https?://github\.com/user-attachments/files/[^\s)>\"'\]]+"
    r"\.(?:png|jpe?g|gif|webp|svg|heic|heif|tiff?|bmp|mp4|m4v|mov|webm|mkv|avi)\b",
    re.I | re.S,
)
VERSION = re.compile(r"(?<![\d.])1\.0\.\d+\.\d+(?![\d.]*\d)")
HASH = re.compile(r"(?<![0-9a-f])[0-9a-f]{64}(?![0-9a-f])", re.I)
REPO = re.compile(
    r"(?:https?://)?(?<![\w.-])(?:www\.)?(?:github\.com|raw\.githubusercontent\.com)"
    r"/([\w-]+)/([\w.-]*[\w-])[^\s)>\"'\]]*",
    re.I,
)
# First parts of github.com addresses that are pages, not accounts.
PAGES = set("about apps assets collections contact customer-stories enterprise explore features login marketplace "
            "notifications orgs pricing repos search security settings sponsors topics trending user-attachments".split())


def words_pattern(text):
    """The restricted words. Each also matches with more letters after it, not in the middle of another word."""
    words = [re.escape(w.strip()) for w in re.split(r"[,\n]", text) if w.strip()]
    return re.compile(rf"(?<![a-z])(?:{'|'.join(words)})[a-z]*", re.I) if words else None


def repo_key(owner, name):
    return f"{owner}/{name.removesuffix('.git')}".lower()


def own_links(root):
    """The repositories this checkout names itself: its dependencies."""
    out = subprocess.run(["git", "-C", root, "grep", "-I", "-h", "-i", "-E", r"github\.com|raw\.githubusercontent\.com"],
                         capture_output=True, text=True, errors="replace", check=True).stdout
    return {repo_key(*m.groups()) for m in REPO.finditer(out)}


class Rules:
    def __init__(self, words, allowed, owner):
        self.words, self.allowed, self.owner = words_pattern(words), allowed, owner.lower()

    def other_repo(self, match):
        owner, name = match[1].lower(), match[2].lower().removesuffix(".git")
        return not (owner in PAGES or owner == self.owner or name == "winmac" or f"{owner}/{name}" in self.allowed)

    def cut(self, text):
        """The text without restricted parts, and the reasons for what was cut."""
        reasons = []

        def swap(reason, test=lambda m: True):
            def one(match):
                if not test(match):
                    return match[0]
                reasons.append(reason)
                return CUT_TEXT
            return one

        text = REPO.sub(swap("link to another repository", self.other_repo), text)
        text = HASH.sub(swap("hash"), text)
        text = VERSION.sub(swap("version number"), text)
        if self.words:
            text = self.words.sub(swap("word"), text)
        return text, sorted(set(reasons))

    def judge(self, post, is_comment):
        """What to do with a post: (action, fields to change, reasons). The action is "", "edit" or "delete"."""
        user = post.get("user") or {}
        if user.get("type") == "Bot" or (user.get("login") or "").lower() == self.owner:
            return "", {}, []
        body = post.get("body") or ""
        # Pictures first: a comment whose only fault is in a picture's address or caption is not deleted.
        clean, pictures = MEDIA.subn(MEDIA_TEXT, body)
        reasons = ["picture or video"] if pictures else []
        clean, found = self.cut(clean)
        if is_comment:
            if found:
                return "delete", {}, found
            return ("edit", {"body": clean}, reasons) if pictures else ("", {}, [])
        title, in_title = self.cut(post.get("title") or "")
        fields = {}
        if clean != body:
            fields["body"] = clean
        if in_title:
            fields["title"] = title
        return ("edit" if fields else ""), fields, sorted(set(reasons + found + in_title))


def api(path, method="GET", fields=None, pages=False):
    cmd = ["gh", "api", "-X", method, path]
    if pages:
        cmd += ["--paginate", "--slurp"]
    if fields is not None:
        cmd += ["--input", "-"]
    done = subprocess.run(cmd, input=json.dumps(fields) if fields is not None else None, capture_output=True, text=True)
    if done.returncode:
        # Not the answer's text: it can quote the post.
        code = re.search(r"HTTP (\d+)", done.stderr)
        raise ApiError(int(code[1]) if code else 0)
    data = json.loads(done.stdout) if done.stdout.strip() else None
    return [item for page in data for item in page] if pages else data


class ApiError(Exception):
    pass


def handle(rules, path, post, is_comment, apply):
    """Acts on one post. False when GitHub refused."""
    action, fields, reasons = rules.judge(post, is_comment)
    if not action:
        return True
    if not apply:
        print(f"would {action}: {post['html_url']} ({', '.join(reasons)})", flush=True)
        return True
    try:
        # A list can be minutes old by now: judge the post as it is, so that an edit made since is not overwritten.
        post = api(path)
        action, fields, reasons = rules.judge(post, is_comment)
        if not action:
            return True
        print(f"{action}: {post['html_url']} ({', '.join(reasons)})", flush=True)
        api(path, "DELETE" if action == "delete" else "PATCH", None if action == "delete" else fields)
    except ApiError as error:
        if error.args[0] == 404:  # its author was faster
            return True
        print(f"::error::GitHub refused to {action} {post['html_url']} (HTTP {error.args[0]})")
        return False
    return True


def hourly(name, post):
    """Whether the hourly run looks at a post: comments on a diff, and pull requests opened since the clean-up started."""
    return name == "pulls/comments" or (name == "issues" and "pull_request" in post and post["created_at"] >= STARTED)


def event_path(repo, event):
    """The API address of the post an event is about, and whether it is a comment."""
    if "comment" in event:
        kind = "pulls" if "pull_request_review_id" in event["comment"] else "issues"
        return f"repos/{repo}/{kind}/comments/{event['comment']['id']}", True
    return f"repos/{repo}/issues/{event['issue']['number']}", False


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=["event", "sweep"])
    parser.add_argument("--since")
    parser.add_argument("--only", choices=["hourly"])
    parser.add_argument("--apply", action="store_true")
    args = parser.parse_args()
    repo = os.environ["GITHUB_REPOSITORY"]
    words = os.environ.get("MODERATION_WORDS", "")
    if not words.strip():
        print("::warning::The secret MODERATION_WORDS is empty: no word is looked for.")
    root = os.path.dirname(os.path.abspath(__file__))
    root = subprocess.run(["git", "-C", root, "rev-parse", "--show-toplevel"], capture_output=True, text=True,
                          check=True).stdout.strip()
    rules = Rules(words, own_links(root), repo.split("/")[0])

    if args.mode == "event":
        with open(os.environ["GITHUB_EVENT_PATH"], encoding="utf-8") as file:
            path, is_comment = event_path(repo, json.load(file))
        try:
            post = api(path)  # as it is now, not as it was when the event was sent
        except ApiError as error:
            if error.args[0] == 404:
                return 0
            raise
        return 0 if handle(rules, path, post, is_comment, True) else 1

    if not args.since:
        parser.error("sweep needs --since")
    ok = True
    # A pull request's title and text are those of its issue.
    lists = [("pulls/comments", True), ("issues", False)]
    if args.only != "hourly":
        lists.append(("issues/comments", True))
    for name, is_comment in lists:
        state = "" if is_comment else "&state=all"
        for post in api(f"repos/{repo}/{name}?since={args.since}&per_page=100{state}", pages=True):
            if args.only == "hourly" and not hourly(name, post):
                continue
            path = f"repos/{repo}/{name}/{post['id'] if is_comment else post['number']}"
            ok &= handle(rules, path, post, is_comment, args.apply)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
