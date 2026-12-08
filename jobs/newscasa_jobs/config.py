"""Settings for the jobs, read from environment variables.

Locally they come from the .env file in the repo root.
In GitHub Actions they come from repository secrets.
"""

import os
from dataclasses import dataclass
from pathlib import Path

from dotenv import load_dotenv

REPO_ROOT = Path(__file__).resolve().parents[2]
load_dotenv(REPO_ROOT / ".env")


@dataclass(frozen=True)
class Settings:
    supabase_url: str
    supabase_secret_key: str
    feed_timeout_s: float = 20.0          # give up on a slow feed after this long
    min_fetch_interval_min: int = 50      # skip feeds fetched more recently than this
    max_consecutive_failures: int = 3     # deactivate a feed after this many failures in a row
    summary_max_chars: int = 500          # snippets only, never full articles
    user_agent: str = "NewscasaBot/0.1 (news aggregator)"


def get_settings() -> Settings:
    missing = [name for name in ("SUPABASE_URL", "SUPABASE_SECRET_KEY") if not os.getenv(name)]
    if missing:
        raise RuntimeError(f"Missing environment variables: {', '.join(missing)}")
    return Settings(
        supabase_url=os.environ["SUPABASE_URL"],
        supabase_secret_key=os.environ["SUPABASE_SECRET_KEY"],
    )