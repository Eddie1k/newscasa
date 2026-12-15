"""Ingestion job: read every due feed and store new articles.

Run with:  python -m newscasa_jobs.ingest
"""

import logging
import sys

import httpx

from . import db as database
from .config import get_settings
from .feeds import fetch_feed

log = logging.getLogger("newscasa.ingest")


def build_rows(feed: dict, items) -> list[dict]:
    outlet = feed["outlets"]
    rows, seen = [], set()
    for item in items:
        if item.url in seen:
            continue
        seen.add(item.url)
        rows.append(
            {
                "kind": "outlet_article",
                "outlet_id": outlet["id"],
                "feed_id": feed["id"],
                "title": item.title,
                "url": item.url,
                "summary": item.summary,
                "published_at": item.published_at.isoformat(),
                "country": outlet["country"],
                "language": outlet["language"],
                "status": "published",
            }
        )
    return rows


def run() -> int:
    settings = get_settings()
    db = database.connect(settings)
    feeds = database.due_feeds(db, settings)
    log.info("%d feeds due", len(feeds))

    new_total, failed = 0, 0
    with httpx.Client(headers={"User-Agent": settings.user_agent}) as http:
        for feed in feeds:
            name = f"{feed['outlets']['name']} / {feed['section']}"
            try:
                items = fetch_feed(feed["url"], settings, http)
                new = database.insert_articles(db, build_rows(feed, items))
                database.mark_feed_ok(db, feed["id"])
                new_total += new
                log.info("%s: %d items, %d new", name, len(items), new)
            except httpx.HTTPStatusError as exc:
                if exc.response.status_code == 429:  # "too many requests": not broken, just busy
                    log.warning("%s rate-limited (429); will try again next run", name)
                    continue
                failed += 1
                deactivated = database.mark_feed_failed(db, feed, settings)
                log.warning("%s failed: %s%s", name, exc, " (deactivated)" if deactivated else "")
            except Exception as exc:  # one bad feed must not stop the rest
                failed += 1
                deactivated = database.mark_feed_failed(db, feed, settings)
                log.warning("%s failed: %s%s", name, exc, " (deactivated)" if deactivated else "")

    log.info("Done: %d new articles, %d of %d feeds failed", new_total, failed, len(feeds))
    return 1 if feeds and failed == len(feeds) else 0


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    logging.getLogger("httpx").setLevel(logging.WARNING)  # hide one log line per request
    sys.exit(run())