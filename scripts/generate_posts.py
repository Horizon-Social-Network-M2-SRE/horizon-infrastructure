#!/usr/bin/env python3
"""Fills the feed of the local stack with demo posts.

Three demo users (Ada, Alan and Grace), connected to each other, post in turn. They are created on
the first run and reused afterwards. A feed only shows your own posts and those of your connections:
sign in as one of them, or use --connect-to with your name and accept a request in the web app.

The api limits posting (20 a minute by default): the script waits and goes on when it is told to.
Posts are never deleted, so it only talks to this machine unless --allow-remote is given.

    python3 scripts/generate_posts.py                  # 15 posts on http://localhost:8080
    python3 scripts/generate_posts.py --posts 50 --delay 2
    python3 scripts/generate_posts.py --connect-to "Sara Ben Ali"
"""

import argparse
import json
import random
import time
import urllib.error
import urllib.parse
import urllib.request

PASSWORD = "horizon-demo-password"
AUTHORS = [("Ada", "Lovelace"), ("Alan", "Turing"), ("Grace", "Hopper")]
TEXTS = [
    "Reminder: the lab report is due on Friday.",
    "The exam dates are online.",
    "Who wants to review for the networks exam together?",
    "The library stays open until 22:00 this week.",
    "I pushed my notes on Kubernetes probes, tell me what is missing.",
    "Does anyone have the slides of the last lecture?",
    "Our project demo went well, thank you all!",
    "The room changed: we are in B204 tomorrow.",
    "I am looking for a teammate for the hackathon.",
    "Grafana finally shows green everywhere 🎉",
    "Is the cafeteria open during the holidays?",
    "Two seats left in the study group on Thursday, write to me.",
    "Tip: read the logs before you restart the pod.",
    "Found a blue notebook in the lab, it is at the front desk.",
    "First internship interview tomorrow, wish me luck!",
]


def call(base, method, path, token=None, body=None, form=None):
    """One request, as (status, answer). Waits and tries again on a 429."""
    headers, data = {}, None
    if token:
        headers["Authorization"] = f"Bearer {token}"
    if body is not None:
        data, headers["Content-Type"] = json.dumps(body).encode(), "application/json"
    if form is not None:
        data = urllib.parse.urlencode(form).encode()
    while True:
        request = urllib.request.Request(f"{base}/api{path}", data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(request, timeout=10) as answer:
                return answer.status, json.loads(answer.read() or "null")
        except urllib.error.HTTPError as error:
            if error.code != 429:
                return error.code, error.read().decode(errors="replace")
            wait = int(error.headers.get("Retry-After") or 5) + 1
            print(f"  limit reached, waiting {wait} s")
            time.sleep(wait)
        except (urllib.error.URLError, TimeoutError) as error:
            raise SystemExit(f"Cannot reach {base}: {error}. Is the stack up (make up-local)?") from None


def expect(result, *statuses):
    status, answer = result
    if status not in statuses:
        raise SystemExit(f"Unexpected answer {status}: {answer}")
    return answer


def sign_in(base, first, last):
    """The demo user's email, id and token; creates the account the first time."""
    email = f"{first.lower()}.demo@example.com"
    login = {"username": email, "password": PASSWORD}
    status, answer = call(base, "POST", "/auth/login", form=login)
    if status == 401:
        user = {"userType": "student", "firstName": first, "lastName": last, "email": email}
        expect(call(base, "POST", "/auth/register", body={**user, "major": "SRE", "password": PASSWORD}), 200, 201)
        status, answer = call(base, "POST", "/auth/login", form=login)
    token = expect((status, answer), 200)["access_token"]
    return {"name": first, "email": email, "token": token, "id": expect(call(base, "GET", "/users/me", token), 200)["id"]}


def connect(base, a, b):
    status, answer = call(base, "POST", "/connections", a["token"], {"userId": b["id"]})
    if status == 409:  # already connected by an earlier run
        return
    request = expect((status, answer), 200, 201)
    expect(call(base, "POST", f"/connections/{request['id']}/accept", b["token"]), 200)


def find_person(base, token, name):
    page = expect(call(base, "GET", "/users?" + urllib.parse.urlencode({"q": name, "limit": 50}), token), 200)
    found = [p for p in page["items"] if f"{p['firstName']} {p['lastName']}".casefold() == name.strip().casefold()]
    if len(found) != 1:
        raise SystemExit(f"--connect-to needs the full name of one person: {len(found)} found for '{name}'")
    return found[0]["id"]


def ask_to_connect(base, users, person_id):
    """Each demo user sends the person a request, unless there is already a link between them."""
    sent = 0
    for user in users:
        status, answer = call(base, "POST", "/connections", user["token"], {"userId": person_id})
        if status != 409:
            expect((status, answer), 200, 201)
            sent += status == 201
    return sent


def main():
    parser = argparse.ArgumentParser(description="Fill the feed of the local stack with demo posts.")
    parser.add_argument("--base", default="http://localhost:8080", help="address of the gateway")
    parser.add_argument("--posts", type=int, default=15, help="how many posts (default 15)")
    parser.add_argument("--delay", type=float, default=0.2, help="seconds between two posts (default 0.2)")
    parser.add_argument("--connect-to", metavar="NAME", help="full name of a user to send connection requests to")
    parser.add_argument("--allow-remote", action="store_true", help="accept an address that is not this machine")
    args = parser.parse_args()
    if args.posts < 1 or args.delay < 0:
        parser.error("--posts must be at least 1 and --delay cannot be negative")
    if urllib.parse.urlsplit(args.base).hostname not in ("localhost", "127.0.0.1") and not args.allow_remote:
        parser.error("--base is not this machine: add --allow-remote if you really mean it")
    base = args.base.rstrip("/")

    users = [sign_in(base, *author) for author in AUTHORS]
    for i, a in enumerate(users):
        for b in users[i + 1 :]:
            connect(base, a, b)
    sent = ask_to_connect(base, users, find_person(base, users[0]["token"], args.connect_to)) if args.connect_to else 0

    texts = []
    for n in range(args.posts):
        texts = texts or random.sample(TEXTS, len(TEXTS))  # every text once before one comes back
        author = users[n % len(users)]
        text = texts.pop()
        expect(call(base, "POST", "/posts", author["token"], {"text": text}), 201)
        print(f"{n + 1}/{args.posts}  {author['name']}: {text}")
        if n + 1 < args.posts:
            time.sleep(args.delay)

    if sent:
        print(f"\n{args.connect_to} has {sent} new connection request(s): accept them in the web app, under Requests.")
    print(f"\nDone. See them at {base}/login")
    print(f"  email:    {users[0]['email']}  (or {users[1]['email']}, {users[2]['email']})")
    print(f"  password: {PASSWORD}")


if __name__ == "__main__":
    main()
