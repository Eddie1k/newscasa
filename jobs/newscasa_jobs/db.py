"""Database access for the jobs. Uses the secret key, so it bypasses row-level security:
never import this from anything that runs in a browser."""

from datetime import datetime, timedelta, timezone

from supabase import Client, create_client

from .config import Settings


def connect(settings: Settings) -> Client:
    return create_client(settings.supabase_url, settings.supabase_secret_key)


def due_feeds(db: Client, settings: Settings) -> list[dict]:
    """Active feeds not fetched within the minimum interval, with their outlet's details."""
    rows = (
        db.table("feeds")
        .select("id, url, section, failure_count, last_fetched_at, outlets(id, name, country, language)")
        .eq("active", True)
        .execute()
        .data
    )
    cutoff = datetime.now(timezone.utc) - timedelta(minutes=settings.min_fetch_interval_min)
    due = []
    for row in rows:
        last = row["last_fetched_at"]
        if last is None or datetime.fromisoformat(last) < cutoff:
            due.append(row)
    return due


def insert_articles(db: Client, rows: list[dict]) -> int:
    """Insert new articles; ones already stored (same URL) are skipped. Returns how many were new."""
    if not rows:
        return 0
    result = (
        db.table("content")
        .upsert(rows, on_conflict="url", ignore_duplicates=True)
        .execute()
    )
    return len(result.data or [])


def mark_feed_ok(db: Client, feed_id: str) -> None:
    db.table("feeds").update(
        {"last_fetched_at": datetime.now(timezone.utc).isoformat(), "failure_count": 0}
    ).eq("id", feed_id).execute()


def mark_feed_failed(db: Client, feed: dict, settings: Settings) -> bool:
    """Record a failure. Returns True if the feed has now been deactivated."""
    failures = feed["failure_count"] + 1
    deactivate = failures >= settings.max_consecutive_failures
    update = {"failure_count": failures, "last_fetched_at": datetime.now(timezone.utc).isoformat()}
    if deactivate:
        update["active"] = False
    db.table("feeds").update(update).eq("id", feed["id"]).execute()
    return deactivate