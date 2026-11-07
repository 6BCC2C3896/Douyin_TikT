#!/usr/bin/env bash
# ==============================================================================
# DTK Metadata-First Research Smoke & Metrics Extraction
# Traverses discovery graph on TikTok, extracts creators, posts, sounds,
# hashtags, and graph edges, calculates commercial performance metrics,
# and streams results to NDJSON files while verifying zero media downloads.
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DTK_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${DTK_ROOT}"

if ! python3 -c 'import sys' >/dev/null 2>&1; then
    python3() { python "$@"; }
    export -f python3
fi

KEYWORD="${1:-nature}"
MAX_CREATORS="${2:-3}"
OUTPUT_DIR="${3:-output/research-smoke}"

PORT="${DTK_BIND_PORT:-}"
if [[ -z "${PORT}" && -f .env ]]; then
    PORT="$(grep -E '^\s*DTK_BIND_PORT\s*=' .env 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d ' "\r' || true)"
fi
PORT="${PORT:-8008}"

RESEARCH_KEY=""
MEDIA_KEY=""
if [[ -f deploy/local-keys.env ]]; then
    RESEARCH_KEY="$(grep -E '^\s*DTK_RESEARCH_API_KEY\s*=' deploy/local-keys.env 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d ' "\r' || true)"
    MEDIA_KEY="$(grep -E '^\s*DTK_MEDIA_API_KEY\s*=' deploy/local-keys.env 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d ' "\r' || true)"
    if [[ -z "${MEDIA_KEY}" ]]; then
        MEDIA_KEY="$(grep -E '^\s*DTK_MCP_API_KEY\s*=' deploy/local-keys.env 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d ' "\r' || true)"
    fi
fi
RESEARCH_KEY="${RESEARCH_KEY:-${MEDIA_KEY}}"

if [[ -z "${RESEARCH_KEY}" ]]; then
    echo "ERROR: Valid API keys not found in deploy/local-keys.env." >&2
    exit 1
fi

BASE_URL="http://127.0.0.1:${PORT}"
mkdir -p "${OUTPUT_DIR}"

echo "================================================================================"
echo "             DTK METADATA RESEARCH SMOKE & METRICS PIPELINE                     "
echo "================================================================================"
echo "Target API : ${BASE_URL}"
echo "Keyword    : ${KEYWORD} (Max creators: ${MAX_CREATORS})"
echo "Output Dir : ${OUTPUT_DIR}"
echo ""

# Python engine for orchestrating requests and generating NDJSON datasets
python3 - <<EOF
import os, sys, json, math
from datetime import datetime, timezone
import urllib.request, urllib.error

base_url = "${BASE_URL}"
research_key = "${RESEARCH_KEY}"
media_key = "${MEDIA_KEY}" or research_key
keyword = "${KEYWORD}"
max_creators = int("${MAX_CREATORS}")
out_dir = "${OUTPUT_DIR}"

req_attempted = 0
req_succeeded = 0
req_failed = 0
raw_posts_count = 0

def api_get(endpoint, key):
    global req_attempted, req_succeeded, req_failed
    req_attempted += 1
    url = f"{base_url}{endpoint}"
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {key}"})
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            req_succeeded += 1
            return json.loads(resp.read().decode("utf-8"))
    except Exception as e:
        req_failed += 1
        raise e

print("[1/5] Verifying Baseline Media Storage & Archive State...")
storage_before = api_get("/api/v1/downloads/storage", media_key)
dls_before = storage_before["data"]["downloads"]
bytes_before = storage_before["data"]["bytes_total"]

try:
    arch_before = api_get("/api/v1/archive/stats", research_key)
    arch_rows_before = arch_before.get("data", {}).get("contents", 0)
except Exception:
    arch_rows_before = 0

print(f"  Initial Stored Downloads : {dls_before} ({bytes_before} bytes)")
print(f"  Initial Archive Contents : {arch_rows_before} rows")

print(f"\n[2/5] Discovering Creators for keyword '{keyword}'...")
search_res = api_get(f"/api/v1/tiktok/search/users?keyword={keyword}&wait=25", research_key)
all_creators = search_res.get("data", {}).get("items", [])
if not all_creators:
    print(f"ERROR: No creators discovered for keyword '{keyword}'", file=sys.stderr)
    sys.exit(1)

selected = all_creators[:max_creators]
print(f"  Discovered {len(all_creators)} creators; selecting top {len(selected)} for deep inspection:")

creators = {}
posts = {}
sounds = {}
hashtags = {}
edges = []
now = datetime.now(timezone.utc)

for c in selected:
    cid = c["uid"]
    f_count = int(c.get("stats", {}).get("follower_count") or 0)
    creators[cid] = {
        "creator_id": cid,
        "sec_uid": c["sec_uid"],
        "unique_id": c["unique_id"],
        "nickname": c.get("nickname"),
        "follower_count": f_count,
        "total_likes": c.get("stats", {}).get("total_digg", 0),
        "web_url": c.get("web_url"),
        "verified": bool(c.get("verified", False)),
    }
    print(f"    - @{c['unique_id']:<20} (Followers: {f_count:9}, ID: {cid})")
    edges.append({
        "source_type": "keyword",
        "source_id": keyword,
        "relation": "DISCOVERED_CREATOR",
        "target_type": "creator",
        "target_id": cid
    })

def calculate_metrics(p, f_count):
    stats = p.get("stats", {})
    diggs = float(stats.get("digg_count") or 0)
    plays = float(stats.get("play_count") or 0)
    shares = float(stats.get("share_count") or 0)
    collects = float(stats.get("collect_count") or 0)
    comments = float(stats.get("comment_count") or 0)

    eff_plays = max(plays, 1.0)
    eff_followers = max(float(f_count), 1.0)

    age_hours = 0.0
    created_at = p.get("created_at")
    if created_at:
        try:
            # Handles ISO format
            dt = datetime.fromisoformat(created_at.replace("Z", "+00:00"))
            age_hours = round((now - dt).total_seconds() / 3600.0, 2)
        except Exception:
            pass

    return {
        "views_per_follower": round(plays / eff_followers, 4),
        "like_rate": round(diggs / eff_plays, 4),
        "share_rate": round(shares / eff_plays, 4),
        "save_rate": round(collects / eff_plays, 4),
        "comment_rate": round(comments / eff_plays, 4),
        "interaction_rate": round((diggs + shares + collects + comments) / eff_plays, 4),
        "age_hours": age_hours,
    }

print("\n[3/5] Extracting Author Catalogs & Calculating Performance Metrics...")
for cid, c in creators.items():
    print(f"  Querying posts for @{c['unique_id']}...")
    try:
        sec = urllib.parse.quote(c["sec_uid"])
        p_res = api_get(f"/api/v1/tiktok/user/posts?sec_user_id={sec}&wait=25", research_key)
        items = p_res.get("data", {}).get("items", [])
        raw_posts_count += len(items)
        for p in items:
            pid = p["content_id"]
            metrics = calculate_metrics(p, c["follower_count"])
            posts[pid] = {
                "content_id": pid,
                "creator_id": cid,
                "title": p.get("title"),
                "description": p.get("description"),
                "created_at": p.get("created_at"),
                "duration_ms": p.get("duration_ms"),
                "web_url": p.get("web_url"),
                "stats": p.get("stats", {}),
                "metrics": metrics,
            }
            edges.append({
                "source_type": "creator",
                "source_id": cid,
                "relation": "POSTED",
                "target_type": "post",
                "target_id": pid
            })

            music = p.get("music") or {}
            mid = str(music.get("music_id") or "")
            if mid:
                if mid not in sounds:
                    sounds[mid] = {
                        "music_id": mid,
                        "title": music.get("title"),
                        "author": music.get("author"),
                        "duration_ms": music.get("duration_ms"),
                    }
                edges.append({
                    "source_type": "post",
                    "source_id": pid,
                    "relation": "USES_SOUND",
                    "target_type": "sound",
                    "target_id": mid
                })

            tags = p.get("tags") or []
            if isinstance(tags, str):
                tag_list = tags.split()
            elif isinstance(tags, list):
                tag_list = tags
            else:
                tag_list = []

            for t in tag_list:
                ctag = str(t).lstrip("#").lower()
                if ctag:
                    hashtags[ctag] = {"tag": ctag}
                    edges.append({
                        "source_type": "post",
                        "source_id": pid,
                        "relation": "TAGGED_WITH",
                        "target_type": "hashtag",
                        "target_id": ctag
                    })
    except Exception as e:
        print(f"    Warning: Failed to fetch posts for @{c['unique_id']}: {e}")

print(f"  Collected {len(posts)} posts, {len(sounds)} unique sounds, {len(hashtags)} unique hashtags.")

print("\n[4/5] Expanding Discovery Graph via Top Performing Seed Post...")
if posts:
    top_post = max(posts.values(), key=lambda x: (x.get("stats", {}).get("play_count") or 0))
    top_id = top_post["content_id"]
    print(f"  Seed Post ID: {top_id} (Plays: {top_post.get('stats', {}).get('play_count')}, Title: '{top_post.get('title')}')")
    try:
        rel_res = api_get(f"/api/v1/tiktok/video/related?aweme_id={top_id}&wait=25", research_key)
        rel_items = rel_res.get("data", {}).get("items", [])
        raw_posts_count += len(rel_items)
        for rp in rel_items:
            rpid = rp["content_id"]
            if rpid not in posts:
                posts[rpid] = {
                    "content_id": rpid,
                    "creator_id": (rp.get("author") or {}).get("uid"),
                    "title": rp.get("title"),
                    "description": rp.get("description"),
                    "created_at": rp.get("created_at"),
                    "duration_ms": rp.get("duration_ms"),
                    "web_url": rp.get("web_url"),
                    "stats": rp.get("stats", {}),
                    "metrics": calculate_metrics(rp, 0),
                }
            edges.append({
                "source_type": "post",
                "source_id": top_id,
                "relation": "RELATED_TO",
                "target_type": "post",
                "target_id": rpid
            })
        print(f"  Expanded graph with {len(rel_items)} related posts.")
    except Exception as e:
        print(f"  Warning: Related posts query failed: {e}")

print("\n[5/5] Streaming Datasets to NDJSON & Verifying Zero Media Leaks...")
def write_ndjson(path, data):
    with open(path, "w", encoding="utf-8") as f:
        for item in data:
            f.write(json.dumps(item, ensure_ascii=False) + "\n")

write_ndjson(os.path.join(out_dir, "creators.ndjson"), creators.values())
write_ndjson(os.path.join(out_dir, "posts.ndjson"), posts.values())
write_ndjson(os.path.join(out_dir, "sounds.ndjson"), sounds.values())
write_ndjson(os.path.join(out_dir, "hashtags.ndjson"), hashtags.values())
write_ndjson(os.path.join(out_dir, "edges.ndjson"), edges)

storage_after = api_get("/api/v1/downloads/storage", media_key)
dls_after = storage_after["data"]["downloads"]
bytes_after = storage_after["data"]["bytes_total"]

try:
    arch_after = api_get("/api/v1/archive/stats", research_key)
    arch_rows_after = arch_after.get("data", {}).get("contents", 0)
except Exception:
    arch_rows_after = arch_rows_before
arch_rows_added = max(0, arch_rows_after - arch_rows_before)

# Commercial Rankings
top_eng = max(posts.values(), key=lambda x: x["metrics"]["interaction_rate"]) if posts else None
top_bo  = max(posts.values(), key=lambda x: x["metrics"]["views_per_follower"]) if posts else None
top_sv  = max(posts.values(), key=lambda x: x["metrics"]["save_rate"]) if posts else None
top_sh  = max(posts.values(), key=lambda x: x["metrics"]["share_rate"]) if posts else None

rankings = {
    "top_engagement_post": {"content_id": top_eng["content_id"], "title": top_eng["title"], "interaction_rate": top_eng["metrics"]["interaction_rate"]} if top_eng else None,
    "top_breakout_post":   {"content_id": top_bo["content_id"], "title": top_bo["title"], "views_per_follower": top_bo["metrics"]["views_per_follower"]} if top_bo else None,
    "top_save_rate_post":  {"content_id": top_sv["content_id"], "title": top_sv["title"], "save_rate": top_sv["metrics"]["save_rate"]} if top_sv else None,
    "top_share_rate_post": {"content_id": top_sh["content_id"], "title": top_sh["title"], "share_rate": top_sh["metrics"]["share_rate"]} if top_sh else None,
}

run_data = {
    "run_id": str(now.timestamp()),
    "keyword": keyword,
    "executed_at": now.isoformat(),
    "rankings": rankings,
}
with open(os.path.join(out_dir, "run.json"), "w", encoding="utf-8") as f:
    json.dump(run_data, f, indent=2)

summary = {
    "queries": [keyword],
    "requests_attempted": req_attempted,
    "requests_succeeded": req_succeeded,
    "requests_failed": req_failed,
    "raw_posts": raw_posts_count,
    "unique_posts": len(posts),
    "unique_creators": len(creators),
    "unique_hashtags": len(hashtags),
    "unique_sounds": len(sounds),
    "archive_rows_before": arch_rows_before,
    "archive_rows_after": arch_rows_after,
    "archive_rows_added": arch_rows_added,
    "media_bytes_before": bytes_before,
    "media_bytes_after": bytes_after,
    "downloads_before": dls_before,
    "downloads_after": dls_after,
    "media_leak_free": (dls_before == dls_after),
    "files": {
        "run": os.path.join(out_dir, "run.json"),
        "creators": os.path.join(out_dir, "creators.ndjson"),
        "posts": os.path.join(out_dir, "posts.ndjson"),
        "sounds": os.path.join(out_dir, "sounds.ndjson"),
        "hashtags": os.path.join(out_dir, "hashtags.ndjson"),
        "edges": os.path.join(out_dir, "edges.ndjson"),
        "summary": os.path.join(out_dir, "summary.json"),
    }
}
with open(os.path.join(out_dir, "summary.json"), "w", encoding="utf-8") as f:
    json.dump(summary, f, indent=2)

print(f"  run.json        : Written (with commercial rankings)")
print(f"  creators.ndjson : {len(creators)} records")
print(f"  posts.ndjson    : {len(posts)} records (with commercial metrics)")
print(f"  sounds.ndjson   : {len(sounds)} records")
print(f"  hashtags.ndjson : {len(hashtags)} records")
print(f"  edges.ndjson    : {len(edges)} edges")
print(f"  summary.json    : Written")

if summary["media_leak_free"]:
    print("\nVERIFIED: Zero media downloads incurred during metadata discovery pipeline.")
else:
    print("\nFAILURE: Stored downloads count increased during discovery!", file=sys.stderr)
    sys.exit(1)
EOF

echo "================================================================================"
