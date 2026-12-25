#!/usr/bin/env python3
"""S3-06: drives the local stack and reports how long a post takes to reach its readers.

One author is connected to READERS other users, each with a /ws socket open. The author posts
POSTS times; every reader must receive each post. The delay seen by the client (post answered 201
-> event received) is printed here; the server-side p95 comes from ``feed_delivery_seconds`` in
Prometheus (scripts/measure-delivery.sh reads it).

The client-side delay is the event's ``createdAt`` (set by the api when the post is saved) to the
moment the reader receives it, through the gateway: it includes the Redis publish, the hub and the
network, not the time the POST itself takes. It compares two clocks of the same machine.

Each run signs up READERS + 1 new users (21 by default) and never deletes them: fine on a local
stack, but do not point it at a shared environment.

Needs Python 3.11 or later (datetime.UTC, built-in TimeoutError from asyncio.wait_for, a trailing
"Z" in fromisoformat); it stops with a clear message on an older Python.

    pip install websockets
    python scripts/measure_delivery.py --base http://localhost:8080 --readers 20 --posts 30
"""

import sys

if sys.version_info < (3, 11):  # noqa: UP036 - say why, instead of an ImportError below
    raise SystemExit("measure_delivery.py needs Python 3.11 or later")

import argparse
import asyncio
import json
import statistics
import urllib.error
import urllib.parse
import urllib.request
import uuid
from datetime import UTC, datetime

import websockets

PASSWORD = "correct horse battery"


def call(base, method, path, token=None, json_body=None, form=None):
    data, headers = None, {}
    if json_body is not None:
        data, headers["Content-Type"] = (
            json.dumps(json_body).encode(),
            "application/json",
        )
    if form is not None:
        data, headers["Content-Type"] = (
            urllib.parse.urlencode(form).encode(),
            "application/x-www-form-urlencoded",
        )
    if token:
        headers["Authorization"] = f"Bearer {token}"
    request = urllib.request.Request(
        f"{base}/api{path}", data=data, headers=headers, method=method
    )
    try:
        with urllib.request.urlopen(request, timeout=10) as response:
            return json.loads(response.read() or b"null")
    except urllib.error.HTTPError as error:
        raise SystemExit(
            f"{method} {path} -> {error.code} {error.read().decode()[:200]}"
        ) from None


def sign_up(base, run, name):
    email = f"{name}-{run}@measure.example"
    user = call(
        base,
        "POST",
        "/auth/register",
        json_body={
            "firstName": name,
            "lastName": "Measure",
            "email": email,
            "password": PASSWORD,
            "userType": "student",
            "major": "Computer Science",
        },
    )
    token = call(
        base, "POST", "/auth/login", form={"username": email, "password": PASSWORD}
    )["access_token"]
    return user["id"], token


async def reader(base_ws, token, expected, ready, seen):
    """Receives events until ``expected`` posts arrived; records (postId, perf_counter at receipt)."""
    async with websockets.connect(
        f"{base_ws}/ws", subprotocols=["horizon.v1", f"bearer.{token}"]
    ) as socket:
        ready.append(1)
        while len(seen) < expected:
            event = json.loads(await socket.recv())
            if event.get("type") == "feed.post":
                created = datetime.fromisoformat(event["createdAt"])
                seen.append(
                    (
                        event["postId"],
                        datetime.now(UTC).timestamp() - created.timestamp(),
                    )
                )


async def main(args):
    run = uuid.uuid4().hex[:8]
    base_ws = args.base.replace("http", "ws", 1)
    author_id, author = sign_up(args.base, run, "author")
    readers = [sign_up(args.base, run, f"reader{i}") for i in range(args.readers)]
    for _user_id, token in readers:
        sent = call(
            args.base,
            "POST",
            "/connections",
            token=token,
            json_body={"userId": author_id},
        )
        call(args.base, "POST", f"/connections/{sent['id']}/accept", token=author)
    print(f"{args.readers} readers connected to the author")

    ready, seen = [], [[] for _ in readers]
    tasks = [
        asyncio.create_task(reader(base_ws, token, args.posts, ready, seen[i]))
        for i, (_, token) in enumerate(readers)
    ]
    while len(ready) < args.readers:
        await asyncio.sleep(0.1)
    await asyncio.sleep(1)  # the hub subscribes right after the handshake

    posted = set()
    for i in range(args.posts):
        post = await asyncio.to_thread(
            call, args.base, "POST", "/posts", author, {"text": f"measure {run} #{i}"}
        )
        posted.add(post["id"])
        await asyncio.sleep(args.gap)
    try:
        await asyncio.wait_for(asyncio.gather(*tasks), timeout=args.wait)
    except TimeoutError:
        pass

    raw = [delay for socket_seen in seen for pid, delay in socket_seen if pid in posted]
    negative = [delay for delay in raw if delay < 0]
    if negative:
        # A delay below zero is a clock gap between the api and this script, not a fast delivery.
        print(
            f"warning: {len(negative)} negative delays (min {min(negative):.3f}s): the api and this "
            "machine disagree on the time; client-side numbers are counted as 0 and understate the delay"
        )
    delays = [max(delay, 0.0) for delay in raw]
    expected = args.readers * args.posts
    print(f"deliveries: {len(delays)} / {expected} expected")
    if not delays:
        raise SystemExit("nothing was delivered")
    delays.sort()
    p95 = delays[min(len(delays) - 1, int(0.95 * len(delays)))]
    print(
        f"client-side (post saved -> event received): p50 {statistics.median(delays):.3f}s  p95 {p95:.3f}s  max {delays[-1]:.3f}s"
    )
    if len(delays) < expected:
        raise SystemExit(f"{expected - len(delays)} deliveries missing")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--base", default="http://127.0.0.1:8080", help="gateway URL")
    parser.add_argument("--readers", type=int, default=20)
    parser.add_argument("--posts", type=int, default=30)
    parser.add_argument(
        "--gap", type=float, default=0.2, help="seconds between two posts"
    )
    parser.add_argument(
        "--wait", type=float, default=15, help="seconds to wait for the last events"
    )
    asyncio.run(main(parser.parse_args()))
