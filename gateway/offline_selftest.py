"""Stand-alone check of offline.py on the gateway host: `python offline_selftest.py` serves only the
offline routes on port 8099 with a throwaway login, using the provider settings from .env."""
import os
from pathlib import Path
from urllib.parse import quote

import uvicorn
from dotenv import load_dotenv
from fastapi import FastAPI, HTTPException

import offline

load_dotenv(Path(__file__).resolve().parent / ".env")
BASE = os.getenv("PROVIDER_BASE_URL", "").strip().rstrip("/")
USER = os.getenv("PROVIDER_USERNAME", "").strip()
PASS = os.getenv("PROVIDER_PASSWORD", "").strip()


def upstream(kind: str, ref: str) -> str:
    return f"{BASE}/{kind}/{quote(USER, safe='')}/{quote(PASS, safe='')}/{ref}"


def auth(u: str, p: str) -> None:
    if (u, p) != ("selftest", "selftest"):
        raise HTTPException(status_code=401, detail="no")


app = FastAPI()
offline.setup(root=Path(os.getenv("RUNTIME_DIR", "/tmp")) / "offline_selftest", upstream_url=upstream,
              require_auth=auth, max_gb=6)
app.include_router(offline.router)

if __name__ == "__main__":
    uvicorn.run(app, host="127.0.0.1", port=8099, log_level="warning")
