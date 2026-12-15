"""Fetch an RSS feed and turn its items into clean records."""

import html
import re
from dataclasses import dataclass
from datetime import datetime, timezone

import feedparser
import httpx

from .config import Settings
from .urls import canonical_url

TAG_RE = re.compile(r"<[^>]+>")
SPACE_RE = re.compile(r"\s+")


@dataclass
class FeedItem:
    title: str
    url: str
    summary: str | None
    published_at: datetime


def clean_text(value: str | None, max_chars: int | None = None) -> str | None:
    if not value:
        return None
    text = SPACE_RE.sub(" ", html.unescape(TAG_RE.sub(" ", value))).strip()
    if max_chars and len(text) > max_chars:
        text = text[: max_chars - 1].rsplit(" ", 1)[0] + "…"
    return text or None


def _published(entry) -> datetime:
    now = datetime.now(timezone.utc)
    parsed = entry.get("published_parsed") or entry.get("updated_parsed")
    if not parsed:
        return now
    when = datetime(*parsed[:6], tzinfo=timezone.utc)
    return min(when, now)  # some feeds send future dates


def parse_feed(content: bytes, settings: Settings) -> list[FeedItem]:
    parsed = feedparser.parse(content)
    if parsed.bozo and not parsed.entries:
        raise ValueError(f"Not a readable feed: {parsed.bozo_exception}")
    items: list[FeedItem] = []
    for entry in parsed.entries:
        title = clean_text(entry.get("title"))
        link = entry.get("link")
        if not title or not link:
            continue
        items.append(
            FeedItem(
                title=title,
                url=canonical_url(link),
                summary=clean_text(entry.get("summary"), settings.summary_max_chars),
                published_at=_published(entry),
            )
        )
    return items


def fetch_feed(url: str, settings: Settings, client: httpx.Client) -> list[FeedItem]:
    response = client.get(url, timeout=settings.feed_timeout_s, follow_redirects=True)
    response.raise_for_status()
    return parse_feed(response.content, settings)