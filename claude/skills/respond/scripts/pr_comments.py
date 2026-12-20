#!/usr/bin/env python3
"""Fetch a pull request's review comments, and post replies to them.

  pr_comments.py fetch <pr-url> <dir>
      Write <dir>/comments.json (for `reply`) and <dir>/comments.md (to read).
  pr_comments.py reply <dir> [--dry-run]
      Post <dir>/replies.json, an object of {"C1": "reply text", ...}.
      Inline comments get a reply in their thread. The others have no thread,
      so their replies go together into one comment on the pull request.
      A thread that changed since the fetch is held, not answered. Posted
      replies are recorded in <dir>/posted.json and never posted twice.
      Exit 0: all posted. 1: some held or failed, as listed.
"""
import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

URL = re.compile(r"https?://([^/]+)/([^/]+)/([^/]+)/pull/(\d+)")
PR_FIELDS = """title url state isDraft viewerDidAuthor author{login} baseRefName headRefName headRefOid
  isCrossRepository maintainerCanModify headRepository{nameWithOwner url sshUrl viewerPermission}"""
COMMENT = "databaseId url body createdAt state author{login __typename} authorAssociation"
LISTS = {
    "reviewThreads": f"""id isResolved isOutdated path line originalLine
        comments(first:100){{totalCount nodes{{{COMMENT} diffHunk}}}}""",
    "reviews": COMMENT,
    "comments": COMMENT.replace(" state", ""),
}


def gh(host, *args, payload=None):
    done = subprocess.run(["gh", "api", "--hostname", host, *args, *(["--input", "-"] if payload else [])],
                          input=json.dumps(payload) if payload else None, capture_output=True, text=True)
    if done.returncode:
        raise RuntimeError((done.stderr or done.stdout).strip())
    return json.loads(done.stdout)


def graphql(pr, fields, cursor=None):
    query = f"""query($owner:String!,$repo:String!,$number:Int!{',$after:String' if cursor else ''}){{
      viewer{{login}} repository(owner:$owner,name:$repo){{pullRequest(number:$number){{{fields}}}}}}}"""
    variables = {"owner": pr["owner"], "repo": pr["repo"], "number": pr["number"]}
    if cursor:
        variables["after"] = cursor
    answer = gh(pr["host"], "graphql", payload={"query": query, "variables": variables})
    if answer.get("errors"):
        raise RuntimeError("; ".join(e["message"] for e in answer["errors"]))
    if not answer["data"]["repository"] or not answer["data"]["repository"]["pullRequest"]:
        raise RuntimeError("pull request not found")
    return answer["data"]["viewer"]["login"], answer["data"]["repository"]["pullRequest"]


def every(pr, name):
    nodes, cursor = [], None
    while True:
        after = ",after:$after" if cursor else ""
        fields = f"{name}(first:50{after}){{pageInfo{{hasNextPage endCursor}} nodes{{{LISTS[name]}}}}}"
        page = graphql(pr, fields, cursor)[1][name]
        nodes += page["nodes"]
        if not page["pageInfo"]["hasNextPage"]:
            return nodes
        cursor = page["pageInfo"]["endCursor"]


def login(comment):
    return (comment["author"] or {}).get("login", "ghost")


def simplify(comment):
    return {"id": comment["databaseId"], "url": comment["url"], "author": login(comment),
            "bot": (comment["author"] or {}).get("__typename") == "Bot",
            "association": comment["authorAssociation"], "at": comment["createdAt"], "body": comment["body"]}


def collect(pr):
    viewer, about = graphql(pr, PR_FIELDS)
    threads = every(pr, "reviewThreads")
    talk = [simplify(c) | {"kind": "pr"} for c in every(pr, "comments")]
    talk += [simplify(r) | {"kind": "review", "verdict": r["state"]} for r in every(pr, "reviews")
             if r["body"].strip() and r["state"] != "PENDING"]
    talk.sort(key=lambda c: c["at"])

    items = []
    for t in threads:
        comments = t["comments"]["nodes"]
        if not comments or comments[0]["state"] == "PENDING":
            continue
        authors = [login(c) for c in comments]
        # A thread that the viewer opened and nobody else joined is a note to act on.
        answered = authors[-1] == viewer and set(authors) != {viewer}
        items.append({"kind": "thread", "thread": t["id"], "path": t["path"],
                      "line": t["line"] or t["originalLine"], "outdated": t["isOutdated"],
                      "status": "resolved" if t["isResolved"] else "answered" if answered else "open",
                      "truncated": t["comments"]["totalCount"] > len(comments),
                      "hunk": comments[0]["diffHunk"], "comments": [simplify(c) for c in comments]})
    for c in talk:
        # Replies posted by this script link to the comment that they answer.
        linked = any(o["author"] == viewer and f"({c['url']})" in o["body"] for o in talk)
        mine = c["author"] == viewer
        items.append({"kind": c["kind"], "status": "own" if mine else "answered" if linked else "open",
                      "verdict": c.get("verdict"), "comments": [c]})
    items.sort(key=lambda i: i["status"] != "open")
    for number, item in enumerate(items, 1):
        item["key"] = f"C{number}"
    return {"pr": pr, "viewer": viewer, "about": about, "items": items}


def render(data):
    about, out = data["about"], []
    head = about["headRepository"] or {}
    out.append(f"# {about['title']}\n{about['url']}\n\n"
               f"- State: {about['state']}{' (draft)' if about['isDraft'] else ''}\n"
               f"- Author: {(about['author'] or {}).get('login', 'ghost')}; you are {data['viewer']}"
               f"{' (the author)' if about['viewerDidAuthor'] else ' (NOT the author)'}\n"
               f"- Head: {head.get('nameWithOwner', 'DELETED REPOSITORY')} {about['headRefName']} at {about['headRefOid']}"
               f"; your permission there: {head.get('viewerPermission')}"
               f"; maintainers can modify: {about['maintainerCanModify']}\n- Base: {about['baseRefName']}\n")
    for status, title in (("open", "Open"), ("answered", "Already answered (context)"),
                          ("own", "Your own comments (context)"), ("resolved", "Resolved (context)")):
        chosen = [i for i in data["items"] if i["status"] == status]
        if not chosen:
            continue
        out.append(f"## {title}: {len(chosen)}\n")
        for i in chosen:
            where = (f"{i['path']}:{i['line'] or 'file'}{' (outdated)' if i['outdated'] else ''}" if i["kind"] == "thread"
                     else f"review summary, {i['verdict']}" if i["kind"] == "review" else "pull request comment")
            out.append(f"### {i['key']} {where}\n")
            if i["kind"] == "thread" and status == "open":
                out.append("\n".join(f"    {line}" for line in i["hunk"].splitlines()[-12:]) + "\n")
            for c in i["comments"]:
                quoted = "\n".join(f"> {line}".rstrip() for line in c["body"].splitlines())
                out.append(f"**{c['author']}**{' (bot)' if c['bot'] else ''} {c['association']}, {c['at']}, {c['url']}\n{quoted}\n")
            if i.get("truncated"):
                out.append("(Thread has more than 100 comments. Read the rest on GitHub.)\n")
    return "\n".join(out)


def fetch(url, folder):
    match = URL.match(url)
    if not match:
        raise RuntimeError(f"not a pull request link: {url}")
    host, owner, repo, number = match.groups()
    data = collect({"host": host, "owner": owner, "repo": repo, "number": int(number)})
    folder.mkdir(parents=True, exist_ok=True)
    (folder / "comments.json").write_text(json.dumps(data, indent=1), encoding="utf-8")
    (folder / "comments.md").write_text(render(data), encoding="utf-8")
    counts = {}
    for i in data["items"]:
        counts[i["status"]] = counts.get(i["status"], 0) + 1
    print(f"{data['about']['state']} {url}: " + (", ".join(f"{n} {s}" for s, n in counts.items()) or "no comments"))
    return 0


def reply(folder, dry_run):
    data = json.loads((folder / "comments.json").read_text(encoding="utf-8"))
    replies = json.loads((folder / "replies.json").read_text(encoding="utf-8"))
    record = folder / "posted.json"
    posted = json.loads(record.read_text(encoding="utf-8")) if record.exists() else {}
    items, pr = {i["key"]: i for i in data["items"]}, data["pr"]
    bad = [k for k, text in replies.items() if k not in items or not isinstance(text, str) or not text.strip()]
    if bad:
        raise RuntimeError(f"unknown key or empty reply: {', '.join(bad)}; nothing was posted")
    now = collect(pr)["items"]
    threads = {i["thread"]: i for i in now if i["kind"] == "thread"}
    standing = {i["comments"][0]["id"]: i for i in now if i["kind"] != "thread"}
    base, trouble, together = f"repos/{pr['owner']}/{pr['repo']}", 0, []

    def send(keys, path, body):
        if dry_run:
            print(f"--- would post {', '.join(keys)} to {path}\n{body}")
            return 0
        try:
            url = gh(pr["host"], "-X", "POST", path, payload={"body": body})["html_url"]
        except RuntimeError as error:
            print(f"FAILED {', '.join(keys)}: {error}")
            return 1
        posted.update({key: url for key in keys})
        record.write_text(json.dumps(posted, indent=1), encoding="utf-8")
        print(f"posted {', '.join(keys)}: {url}")
        return 0

    for key, text in replies.items():
        item = items[key]
        if key in posted:
            print(f"already posted {key}: {posted[key]}")
            continue
        seen = item["comments"]
        current = threads.get(item["thread"]) if item["kind"] == "thread" else standing.get(seen[0]["id"])
        reason = ("it was deleted" if not current
                  else "it was resolved" if current["status"] == "resolved" != item["status"]
                  else "it has been edited or has new comments"
                  if [(c["id"], c["body"]) for c in current["comments"]] != [(c["id"], c["body"]) for c in seen]
                  else "it has been answered" if current["status"] == "answered" != item["status"] else None)
        if reason:
            print(f"HELD {key}: {reason} since the fetch")
            trouble += 1
        elif item["kind"] == "thread":
            trouble += send([key], f"{base}/pulls/{pr['number']}/comments/{seen[0]['id']}/replies", text.strip())
        else:
            together.append((key, f"Re [{seen[0]['author']}'s comment]({seen[0]['url']}): {text.strip()}"))
    if together:
        trouble += send([k for k, _ in together], f"{base}/issues/{pr['number']}/comments",
                        "\n\n".join(body for _, body in together))
    silent = [k for k, i in items.items() if i["status"] == "open" and k not in replies]
    if silent:
        print(f"open without a reply: {', '.join(silent)}")
    return 1 if trouble else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    p = commands.add_parser("fetch")
    p.add_argument("url")
    p.add_argument("dir", type=Path)
    p = commands.add_parser("reply")
    p.add_argument("dir", type=Path)
    p.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    try:
        return fetch(args.url, args.dir) if args.command == "fetch" else reply(args.dir, args.dry_run)
    except (RuntimeError, OSError, ValueError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
