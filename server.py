import argparse
import asyncio
import json
import logging
import random
import uuid
from collections import deque
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any, Optional

import uvicorn
from fastapi import FastAPI, Query, WebSocket, WebSocketDisconnect
from fastapi.responses import JSONResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel

try:
    from TikTokLive import TikTokLiveClient
    from TikTokLive.events import CommentEvent, ConnectEvent, DisconnectEvent, FollowEvent, GiftEvent

    TIKTOK_AVAILABLE = True
except ImportError:
    TIKTOK_AVAILABLE = False

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(message)s",
)
logger = logging.getLogger("tiktok_overlay")

BASE_DIR = Path(__file__).resolve().parent
STATIC_DIR = BASE_DIR / "static"
CONFIG_PATH = BASE_DIR / "config.json"
FIELDS_PATH = STATIC_DIR / "fields.json"

DEFAULT_CONFIG: dict[str, Any] = {
    "username": "",
    "host": "0.0.0.0",
    "port": 8000,
    "reconnect_interval": 15,
}


def load_config() -> dict[str, Any]:
    config = dict(DEFAULT_CONFIG)
    if CONFIG_PATH.exists():
        try:
            with CONFIG_PATH.open("r", encoding="utf-8-sig") as fh:
                user_cfg = json.load(fh)
            if isinstance(user_cfg, dict):
                config.update(user_cfg)
        except Exception as exc:
            logger.warning("Failed to read config.json (%s); using defaults.", exc)
    return config


class ConnectionManager:
    def __init__(self) -> None:
        self.active_connections: set[WebSocket] = set()
        self.event_seq: int = 0
        self.event_history: deque[dict[str, Any]] = deque(maxlen=100)

    async def connect(self, websocket: WebSocket) -> None:
        await websocket.accept()
        self.active_connections.add(websocket)
        logger.info("Overlay connected (%d active)", len(self.active_connections))

    def disconnect(self, websocket: WebSocket) -> None:
        self.active_connections.discard(websocket)
        logger.info("Overlay disconnected (%d active)", len(self.active_connections))

    async def broadcast(self, payload: dict[str, Any]) -> int:
        self.event_seq += 1
        entry = dict(payload)
        entry["_seq"] = self.event_seq
        self.event_history.append(entry)

        if not self.active_connections:
            return 0
        message = json.dumps(payload, ensure_ascii=False)
        stale: list[WebSocket] = []
        sent = 0
        for ws in list(self.active_connections):
            try:
                await ws.send_text(message)
                sent += 1
            except Exception:
                stale.append(ws)
        for ws in stale:
            self.disconnect(ws)
        return sent


class TestMessageBody(BaseModel):
    username: Optional[str] = None
    nickname: Optional[str] = None
    text: Optional[str] = None
    role: Optional[str] = None  # viewer | mod | sub | vip | streamer
    color: Optional[str] = None
    event_type: str = "comment"  # comment | follow | gift | subscribe | tip
    amount: Optional[int] = None
    gift_name: Optional[str] = None


SAMPLE_GIFTS = [
    ("Rose", 5),
    ("Heart Me", 1),
    ("Finger Heart", 10),
    ("Doughnut", 3),
    ("Galaxy", 1),
    ("Perfume", 2),
]


class TikTokConnectBody(BaseModel):
    username: Optional[str] = None


SAMPLE_USERS = [
    ("stargazer", "StarGazer", "viewer"),
    ("luna_mod", "Luna", "mod"),
    ("sakurafan", "SakuraFan", "sub"),
    ("pixel_vip", "Pixel", "vip"),
    ("blossom_host", "Blossom", "streamer"),
]

SAMPLE_MESSAGES = [
    "This chat overlay is so cute! 🌸",
    "Hello from TikTok Live!",
    "Love the pastel vibes in here ✨",
    "Testing message wrapping with a slightly longer chat message so we can preview the layout!",
    "Hype!! Let's gooo 💜",
]

manager = ConnectionManager()
runtime_config: dict[str, Any] = load_config()
tiktok_state: dict[str, Any] = {
    "active": False,
    "connected": False,
    "phase": "idle",  # idle | connecting | connected | offline | retrying
    "detail": "Not connected",
    "username": "",
    "room_id": None,
}
tiktok_task: Optional[asyncio.Task[Any]] = None


def save_config(cfg: dict[str, Any]) -> None:
    try:
        # Preserve host/port/reconnect_interval from disk if overridden via CLI flags
        disk_cfg = load_config()
        disk_cfg["username"] = cfg.get("username", disk_cfg.get("username", ""))
        with CONFIG_PATH.open("w", encoding="utf-8") as fh:
            json.dump(disk_cfg, fh, indent=4, ensure_ascii=False)
    except Exception as exc:
        logger.warning("Failed to write config.json (%s)", exc)


def load_fields() -> dict[str, Any]:
    if FIELDS_PATH.exists():
        try:
            with FIELDS_PATH.open("r", encoding="utf-8-sig") as fh:
                data = json.load(fh)
            if isinstance(data, dict):
                return data
        except Exception as exc:
            logger.warning("Failed to read fields.json (%s)", exc)
    return {}


def save_fields(fields: dict[str, Any]) -> None:
    with FIELDS_PATH.open("w", encoding="utf-8") as fh:
        json.dump(fields, fh, indent=2, ensure_ascii=False)


def _extract_user_info(event: Any, host_username: str) -> dict[str, Any]:
    user = getattr(event, "user", None)
    username = (
        getattr(user, "unique_id", None)
        or getattr(user, "username", None)
        or "tiktok_user"
    )
    nickname = getattr(user, "nick_name", None) or getattr(user, "nickname", None) or username
    user_id = str(getattr(user, "id", None) or getattr(user, "user_id", None) or username)

    # Detect roles defensively across TikTokLive versions
    is_mod = bool(getattr(user, "is_moderator", False))
    is_sub = bool(
        getattr(user, "is_subscriber", False)
        or getattr(user, "is_subscribe", False)
        or getattr(user, "is_super_fan", False)
        or getattr(event, "user_is_super_fan", False)
    )
    is_vip = bool(getattr(user, "is_top_gifter", False))

    badges = getattr(user, "badges", None) or getattr(user, "badge_list", None) or []
    for badge in badges:
        badge_str = str(badge).lower()
        if "moderator" in badge_str:
            is_mod = True
        if "sub" in badge_str or "member" in badge_str:
            is_sub = True
        if "gifter" in badge_str or "vip" in badge_str:
            is_vip = True

    clean_host = host_username.lstrip("@").lower()
    is_streamer = bool(clean_host and username.lstrip("@").lower() == clean_host)

    return {
        "username": username.lstrip("@"),
        "nickname": nickname,
        "userId": user_id,
        "isMod": is_mod,
        "isSub": is_sub,
        "isVip": is_vip,
        "isStreamer": is_streamer,
    }


async def tiktok_listener_loop(username: str, reconnect_interval: int) -> None:
    clean_username = username.strip().lstrip("@")
    if not clean_username or clean_username.lower() in {"your_tiktok_username", "changeme"}:
        logger.warning(
            "No TikTok username configured. Set 'username' in config.json or pass --username @handle. "
            "Overlay is running in preview mode (use /test to send mock messages)."
        )
        return

    if not TIKTOK_AVAILABLE:
        logger.error(
            "TikTokLive package is not installed. Run: pip install -r requirements.txt"
        )
        return

    seen_msg_ids: set[str] = set()
    seen_msg_order: deque[str] = deque()
    MAX_SEEN_IDS = 300

    tiktok_state["username"] = clean_username
    tiktok_state["active"] = True
    tiktok_state["phase"] = "connecting"
    tiktok_state["detail"] = f"Connecting to @{clean_username}..."

    while True:
        client = TikTokLiveClient(unique_id=f"@{clean_username}")

        @client.on(ConnectEvent)
        async def on_connect(event: ConnectEvent) -> None:
            tiktok_state["connected"] = True
            tiktok_state["phase"] = "connected"
            tiktok_state["room_id"] = getattr(event, "room_id", None)
            tiktok_state["detail"] = f"Connected to @{clean_username}"
            logger.info("Connected to TikTok Live room: @%s (room_id=%s)", clean_username, tiktok_state["room_id"])

        @client.on(DisconnectEvent)
        async def on_disconnect(event: DisconnectEvent) -> None:
            tiktok_state["connected"] = False
            if tiktok_state["active"]:
                tiktok_state["phase"] = "retrying"
                tiktok_state["detail"] = f"Disconnected from @{clean_username} — retrying..."
            logger.warning("Disconnected from TikTok Live room: @%s", clean_username)

        @client.on(CommentEvent)
        async def on_comment(event: CommentEvent) -> None:
            common = getattr(event, "common", None)
            raw_msg_id = getattr(common, "msg_id", None)
            msg_id = str(raw_msg_id) if raw_msg_id else uuid.uuid4().hex
            if raw_msg_id:
                if msg_id in seen_msg_ids:
                    return
                seen_msg_ids.add(msg_id)
                seen_msg_order.append(msg_id)
                while len(seen_msg_order) > MAX_SEEN_IDS:
                    seen_msg_ids.discard(seen_msg_order.popleft())

            info = _extract_user_info(event, clean_username)
            text = getattr(event, "comment", None) or getattr(event, "content", "") or ""
            payload = {
                "type": "comment",
                "username": info["username"],
                "nickname": info["nickname"],
                "text": text,
                "userId": info["userId"],
                "isMod": info["isMod"],
                "isSub": info["isSub"],
                "isVip": info["isVip"],
                "isStreamer": info["isStreamer"],
                "color": "#848796",
                "msgId": msg_id,
            }
            logger.info("[CHAT] %s: %s", payload["nickname"], payload["text"])
            await manager.broadcast(payload)

        @client.on(FollowEvent)
        async def on_follow(event: FollowEvent) -> None:
            info = _extract_user_info(event, clean_username)
            payload = {
                "type": "follow",
                "username": info["username"],
                "nickname": info["nickname"],
                "userId": info["userId"],
                "msgId": uuid.uuid4().hex,
            }
            logger.info("[FOLLOW] %s followed!", payload["nickname"])
            await manager.broadcast(payload)

        @client.on(GiftEvent)
        async def on_gift(event: GiftEvent) -> None:
            # Wait for streakable gifts to finish streaking so we show the final total once
            if getattr(event, "streaking", False):
                return

            common = getattr(event, "common", None)
            raw_msg_id = getattr(common, "msg_id", None)
            msg_id = str(raw_msg_id) if raw_msg_id else uuid.uuid4().hex
            if raw_msg_id:
                if msg_id in seen_msg_ids:
                    return
                seen_msg_ids.add(msg_id)
                seen_msg_order.append(msg_id)
                while len(seen_msg_order) > MAX_SEEN_IDS:
                    seen_msg_ids.discard(seen_msg_order.popleft())

            info = _extract_user_info(event, clean_username)
            gift_obj = getattr(event, "gift", None)
            gift_name = (getattr(gift_obj, "name", None) or "Gift").strip()
            amount = int(getattr(event, "repeat_count", None) or getattr(event, "combo_count", None) or 1)
            payload = {
                "type": "gift",
                "username": info["username"],
                "nickname": info["nickname"],
                "giftName": gift_name,
                "amount": amount,
                "userId": info["userId"],
                "msgId": msg_id,
            }
            logger.info("[GIFT] %s sent %dx %s!", payload["nickname"], amount, gift_name)
            await manager.broadcast(payload)

        try:
            tiktok_state["phase"] = "connecting"
            tiktok_state["detail"] = f"Connecting to @{clean_username}..."
            logger.info("Connecting to TikTok Live for @%s ...", clean_username)
            await client.connect()
        except asyncio.CancelledError:
            tiktok_state["connected"] = False
            # Detach slow websocket teardown so stop/connect API returns instantly
            async def _bg_disconnect(c: Any) -> None:
                try:
                    await asyncio.wait_for(c.disconnect(), timeout=4.0)
                except Exception:
                    pass
            asyncio.create_task(_bg_disconnect(client))
            raise
        except Exception as exc:
            tiktok_state["connected"] = False
            if tiktok_state["active"]:
                exc_name = type(exc).__name__
                if "Offline" in exc_name or "offline" in str(exc).lower():
                    tiktok_state["phase"] = "offline"
                    tiktok_state["detail"] = f"@{clean_username} is offline — retrying in {reconnect_interval}s"
                else:
                    tiktok_state["phase"] = "retrying"
                    tiktok_state["detail"] = f"Retrying @{clean_username} in {reconnect_interval}s ({exc_name})"
            logger.warning(
                "TikTok Live connection ended/failed for @%s (%s). Retrying in %ds...",
                clean_username,
                exc,
                reconnect_interval,
            )
        finally:
            tiktok_state["connected"] = False

        await asyncio.sleep(max(5, reconnect_interval))


def _normalize_username(raw: str) -> str:
    val = (raw or "").strip()
    if "tiktok.com/" in val.lower():
        # Extract @handle from URLs like https://www.tiktok.com/@username/live
        import re
        m = re.search(r"tiktok\.com/@([A-Za-z0-9._-]+)", val, re.IGNORECASE)
        if m:
            val = m.group(1)
    return val.strip().lstrip("@").split("?")[0].split("/")[0].strip()


async def stop_tiktok_listener() -> None:
    global tiktok_task
    old_task = tiktok_task
    tiktok_task = None
    tiktok_state["active"] = False
    tiktok_state["connected"] = False
    tiktok_state["phase"] = "idle"
    tiktok_state["detail"] = "Disconnected"
    tiktok_state["room_id"] = None
    if old_task is not None and not old_task.done():
        old_task.cancel()
        try:
            await asyncio.wait_for(asyncio.shield(old_task), timeout=0.5)
        except (asyncio.CancelledError, asyncio.TimeoutError, Exception):
            pass


async def start_tiktok_listener(username: str) -> None:
    global tiktok_task
    await stop_tiktok_listener()
    clean_username = _normalize_username(username)
    runtime_config["username"] = clean_username
    tiktok_state["username"] = clean_username
    if not clean_username or clean_username.lower() in {"your_tiktok_username", "changeme"}:
        tiktok_state["active"] = False
        tiktok_state["phase"] = "idle"
        tiktok_state["detail"] = "Preview mode (no @username)"
        return
    tiktok_state["active"] = True
    tiktok_state["phase"] = "connecting"
    tiktok_state["detail"] = f"Connecting to @{clean_username}..."
    reconnect_interval = int(runtime_config.get("reconnect_interval", 15))
    tiktok_task = asyncio.create_task(tiktok_listener_loop(clean_username, reconnect_interval))


@asynccontextmanager
async def lifespan(app: FastAPI):
    username = str(runtime_config.get("username", ""))
    await start_tiktok_listener(username)
    try:
        yield
    finally:
        await stop_tiktok_listener()


app = FastAPI(title="TikTok Live Chat Overlay", lifespan=lifespan)


@app.websocket("/ws")
async def websocket_endpoint(websocket: WebSocket) -> None:
    await manager.connect(websocket)
    try:
        while True:
            # Keep connection open; ignore any client ping/text frames
            await websocket.receive_text()
    except WebSocketDisconnect:
        manager.disconnect(websocket)
    except Exception:
        manager.disconnect(websocket)


def _build_test_payload(
    username: Optional[str] = None,
    nickname: Optional[str] = None,
    text: Optional[str] = None,
    role: Optional[str] = None,
    color: Optional[str] = None,
    event_type: str = "comment",
    amount: Optional[int] = None,
    gift_name: Optional[str] = None,
) -> dict[str, Any]:
    sample_user, sample_nick, sample_role = random.choice(SAMPLE_USERS)
    chosen_role = (role or sample_role).lower()
    chosen_user = username or sample_user
    chosen_nick = nickname or (username if username else sample_nick)

    if event_type in {"gift", "tip"}:
        sample_gift, sample_amt = random.choice(SAMPLE_GIFTS)
        return {
            "type": "gift",
            "username": chosen_user,
            "nickname": chosen_nick,
            "giftName": gift_name or sample_gift,
            "amount": amount if amount is not None else sample_amt,
            "msgId": uuid.uuid4().hex,
        }

    if event_type != "comment":
        return {
            "type": event_type,
            "username": chosen_user,
            "nickname": chosen_nick,
            "amount": amount if amount is not None else 1,
            "msgId": uuid.uuid4().hex,
        }

    return {
        "type": "comment",
        "username": chosen_user,
        "nickname": chosen_nick,
        "text": text or random.choice(SAMPLE_MESSAGES),
        "userId": str(random.randint(100000, 999999)),
        "isMod": chosen_role == "mod",
        "isSub": chosen_role == "sub",
        "isVip": chosen_role == "vip",
        "isStreamer": chosen_role == "streamer",
        "color": color or "#848796",
        "msgId": uuid.uuid4().hex,
    }


@app.get("/test")
async def send_test_get(
    username: Optional[str] = Query(default=None),
    nickname: Optional[str] = Query(default=None),
    text: Optional[str] = Query(default=None),
    role: Optional[str] = Query(default=None, description="viewer|mod|sub|vip|streamer"),
    color: Optional[str] = Query(default=None),
    event_type: str = Query(default="comment", description="comment|follow|gift|subscribe"),
    amount: Optional[int] = Query(default=None),
    gift_name: Optional[str] = Query(default=None),
) -> JSONResponse:
    payload = _build_test_payload(
        username=username,
        nickname=nickname,
        text=text,
        role=role,
        color=color,
        event_type=event_type,
        amount=amount,
        gift_name=gift_name,
    )
    clients = await manager.broadcast(payload)
    return JSONResponse({"status": "sent", "clients": clients, "payload": payload})


@app.post("/test")
async def send_test_post(body: TestMessageBody) -> JSONResponse:
    payload = _build_test_payload(
        username=body.username,
        nickname=body.nickname,
        text=body.text,
        role=body.role,
        color=body.color,
        event_type=body.event_type,
        amount=body.amount,
        gift_name=body.gift_name,
    )
    clients = await manager.broadcast(payload)
    return JSONResponse({"status": "sent", "clients": clients, "payload": payload})


@app.get("/health")
async def health() -> JSONResponse:
    return JSONResponse(
        {
            "status": "ok",
            "username": runtime_config.get("username", ""),
            "tiktok_active": tiktok_state["active"],
            "tiktok_connected": tiktok_state["connected"],
            "tiktok_phase": tiktok_state["phase"],
            "tiktok_detail": tiktok_state["detail"],
            "room_id": tiktok_state["room_id"],
            "connected_overlays": len(manager.active_connections),
            "event_seq": manager.event_seq,
        }
    )


@app.post("/tiktok/connect")
async def tiktok_connect_endpoint(body: TikTokConnectBody) -> JSONResponse:
    raw = body.username if body.username is not None else str(runtime_config.get("username", ""))
    username = _normalize_username(raw)
    runtime_config["username"] = username
    save_config(runtime_config)
    await start_tiktok_listener(username)
    return JSONResponse({"status": tiktok_state["phase"], "username": username, "detail": tiktok_state["detail"]})


@app.post("/tiktok/stop")
async def tiktok_stop_endpoint() -> JSONResponse:
    await stop_tiktok_listener()
    return JSONResponse({"status": "stopped", "username": runtime_config.get("username", "")})


@app.get("/events")
async def get_events(since: int = Query(default=0)) -> JSONResponse:
    events = [ev for ev in manager.event_history if ev.get("_seq", 0) > since]
    return JSONResponse({"seq": manager.event_seq, "events": events})


@app.get("/fields")
async def get_fields_endpoint() -> JSONResponse:
    return JSONResponse(load_fields())


@app.post("/fields")
async def update_fields_endpoint(updates: dict[str, Any]) -> JSONResponse:
    fields = load_fields()
    fields.update(updates)
    save_fields(fields)
    await manager.broadcast({"type": "config_update", "fieldData": fields})
    return JSONResponse({"status": "ok", "fieldData": fields})


# Mount static overlay files at "/" AFTER API/WebSocket routes
app.mount("/", StaticFiles(directory=str(STATIC_DIR), html=True), name="static")


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Self-hosted TikTok Live Chat Overlay Server")
    parser.add_argument(
        "--username",
        "-u",
        type=str,
        default=None,
        help="TikTok @username to listen to (overrides config.json)",
    )
    parser.add_argument(
        "--host",
        type=str,
        default=None,
        help="Host interface to bind (default: 0.0.0.0)",
    )
    parser.add_argument(
        "--port",
        "-p",
        type=int,
        default=None,
        help="Port to serve HTTP + WebSocket on (default: 8000)",
    )
    return parser.parse_args()


if __name__ == "__main__":
    args = parse_args()
    if args.username is not None:
        runtime_config["username"] = args.username
    if args.host is not None:
        runtime_config["host"] = args.host
    if args.port is not None:
        runtime_config["port"] = args.port

    host = str(runtime_config.get("host", "0.0.0.0"))
    port = int(runtime_config.get("port", 8000))

    logger.info("Starting overlay server at http://localhost:%d", port)
    logger.info("Send a test chat message anytime via http://localhost:%d/test", port)
    uvicorn.run(app, host=host, port=port, log_level="info")
