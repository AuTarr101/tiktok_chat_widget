import argparse
import asyncio
import json
import logging
import random
import time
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
                await asyncio.wait_for(ws.send_text(message), timeout=2.0)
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
    "session_id": 0,
    "active": False,
    "connected": False,
    "phase": "idle",  # idle | connecting | connected | offline | retrying
    "detail": "Not connected",
    "username": "",
    "room_id": None,
}
tiktok_task: Optional[asyncio.Task[Any]] = None
_tiktok_lifecycle_lock = asyncio.Lock()

# Global bounded deduplication across reconnects
_seen_msg_ids: set[str] = set()
_seen_msg_order: deque[str] = deque()
_MAX_SEEN_IDS = 500
_recent_content_keys: dict[tuple[Any, str, str], float] = {}


def _is_duplicate_event(
    raw_msg_id: Any,
    room_id: Any,
    user_id: str,
    content_key: str,
    window_sec: float = 4.0,
) -> tuple[bool, str]:
    msg_id = str(raw_msg_id) if raw_msg_id else uuid.uuid4().hex
    if raw_msg_id:
        if msg_id in _seen_msg_ids:
            return True, msg_id
        _seen_msg_ids.add(msg_id)
        _seen_msg_order.append(msg_id)
        while len(_seen_msg_order) > _MAX_SEEN_IDS:
            _seen_msg_ids.discard(_seen_msg_order.popleft())

    # Secondary time-window dedup (catches replays without msg_id or duplicate frames)
    now = time.monotonic()
    if len(_recent_content_keys) > 400:
        cutoff = now - 30.0
        for k in [k for k, ts in _recent_content_keys.items() if ts < cutoff]:
            _recent_content_keys.pop(k, None)
    ck = (room_id, user_id, content_key)
    prev = _recent_content_keys.get(ck)
    if prev is not None and (now - prev) < window_sec:
        return True, msg_id
    _recent_content_keys[ck] = now
    return False, msg_id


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


async def _safe_close_tiktok_client(client: Any, ws_task: Optional[asyncio.Task[Any]]) -> None:
    """Cleanly shut down a TikTokLive 7.x client inside a running asyncio loop without calling _clean_tasks()."""
    try:
        client.remove_all_listeners()
    except Exception:
        pass
    try:
        await asyncio.wait_for(client.disconnect(close_client=False), timeout=3.0)
    except (asyncio.CancelledError, Exception):
        pass
    if ws_task is not None and not ws_task.done():
        ws_task.cancel()
        try:
            await asyncio.wait_for(ws_task, timeout=1.0)
        except (asyncio.CancelledError, Exception):
            pass
    web = getattr(client, "_web", None)
    if web is not None and hasattr(web, "close"):
        try:
            await asyncio.wait_for(web.close(), timeout=2.0)
        except (asyncio.CancelledError, Exception):
            pass


async def tiktok_listener_loop(username: str, reconnect_interval: int, my_session: int) -> None:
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

    def is_current() -> bool:
        return tiktok_state["session_id"] == my_session and tiktok_state["active"]

    while is_current():
        client = TikTokLiveClient(unique_id=f"@{clean_username}")
        ws_task: Optional[asyncio.Task[Any]] = None
        client_room_id: Any = None
        retry_delay = max(5, reconnect_interval)

        @client.on(ConnectEvent)
        async def on_connect(event: ConnectEvent) -> None:
            nonlocal client_room_id
            if not is_current():
                return
            client_room_id = getattr(event, "room_id", None) or getattr(client, "room_id", None)
            tiktok_state["connected"] = True
            tiktok_state["phase"] = "connected"
            tiktok_state["room_id"] = client_room_id
            tiktok_state["detail"] = f"Connected to @{clean_username}"
            logger.info("Connected to TikTok Live room: @%s (room_id=%s)", clean_username, client_room_id)

        @client.on(DisconnectEvent)
        async def on_disconnect(event: DisconnectEvent) -> None:
            if not is_current():
                return
            tiktok_state["connected"] = False
            tiktok_state["phase"] = "retrying"
            tiktok_state["detail"] = f"Disconnected from @{clean_username} — retrying..."
            logger.warning("Disconnected from TikTok Live room: @%s", clean_username)

        @client.on(CommentEvent)
        async def on_comment(event: CommentEvent) -> None:
            if not is_current():
                return
            info = _extract_user_info(event, clean_username)
            text = (getattr(event, "comment", None) or getattr(event, "content", "") or "").strip()
            if not text:
                return
            common = getattr(event, "common", None)
            raw_msg_id = getattr(common, "msg_id", None)
            is_dup, msg_id = _is_duplicate_event(raw_msg_id, client_room_id, info["userId"], f"c:{text}", window_sec=4.0)
            if is_dup:
                return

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
            logger.info("[CHAT @%s] %s: %s", clean_username, payload["nickname"], payload["text"])
            await manager.broadcast(payload)

        @client.on(FollowEvent)
        async def on_follow(event: FollowEvent) -> None:
            if not is_current():
                return
            info = _extract_user_info(event, clean_username)
            common = getattr(event, "common", None)
            raw_msg_id = getattr(common, "msg_id", None)
            is_dup, msg_id = _is_duplicate_event(raw_msg_id, client_room_id, info["userId"], "follow", window_sec=30.0)
            if is_dup:
                return
            payload = {
                "type": "follow",
                "username": info["username"],
                "nickname": info["nickname"],
                "userId": info["userId"],
                "msgId": msg_id,
            }
            logger.info("[FOLLOW @%s] %s followed!", clean_username, payload["nickname"])
            await manager.broadcast(payload)

        @client.on(GiftEvent)
        async def on_gift(event: GiftEvent) -> None:
            if not is_current():
                return
            # Wait for streakable gifts to finish streaking so we show the final total once
            if getattr(event, "streaking", False):
                return

            info = _extract_user_info(event, clean_username)
            gift_obj = getattr(event, "gift", None)
            gift_name = (getattr(gift_obj, "name", None) or "Gift").strip()
            amount = int(getattr(event, "repeat_count", None) or getattr(event, "combo_count", None) or 1)
            common = getattr(event, "common", None)
            raw_msg_id = getattr(common, "msg_id", None)
            is_dup, msg_id = _is_duplicate_event(raw_msg_id, client_room_id, info["userId"], f"g:{gift_name}:{amount}", window_sec=5.0)
            if is_dup:
                return

            payload = {
                "type": "gift",
                "username": info["username"],
                "nickname": info["nickname"],
                "giftName": gift_name,
                "amount": amount,
                "userId": info["userId"],
                "msgId": msg_id,
            }
            logger.info("[GIFT @%s] %s sent %dx %s!", clean_username, payload["nickname"], amount, gift_name)
            await manager.broadcast(payload)

        try:
            if not is_current():
                break
            tiktok_state["phase"] = "connecting"
            tiktok_state["detail"] = f"Connecting to @{clean_username}..."
            logger.info("Connecting to TikTok Live for @%s (session=%d) ...", clean_username, my_session)
            # Use client.start() + await ws_task directly to avoid TikTokLive 7.x's broken _clean_tasks() on cancel
            ws_task = await client.start()
            await ws_task
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            if not is_current():
                break
            tiktok_state["connected"] = False
            exc_name = type(exc).__name__
            exc_str = str(exc)
            if "DEVICE_BLOCKED" in exc_str:
                retry_delay = 3
                tiktok_state["phase"] = "connecting"
                tiktok_state["detail"] = f"Refreshing TikTok session for @{clean_username}..."
            elif "Offline" in exc_name or "offline" in exc_str.lower():
                tiktok_state["phase"] = "offline"
                tiktok_state["detail"] = f"@{clean_username} is offline — retrying in {retry_delay}s"
            else:
                tiktok_state["phase"] = "retrying"
                tiktok_state["detail"] = f"Retrying @{clean_username} in {retry_delay}s ({exc_name})"
            logger.warning(
                "TikTok Live connection ended/failed for @%s (%s). Retrying in %ds...",
                clean_username,
                exc,
                retry_delay,
            )
        finally:
            await _safe_close_tiktok_client(client, ws_task)
            if is_current():
                tiktok_state["connected"] = False

        if not is_current():
            break
        await asyncio.sleep(retry_delay)


def _normalize_username(raw: str) -> str:
    val = (raw or "").strip()
    if "tiktok.com/" in val.lower():
        # Extract @handle from URLs like https://www.tiktok.com/@username/live
        import re
        m = re.search(r"tiktok\.com/@([A-Za-z0-9._-]+)", val, re.IGNORECASE)
        if m:
            val = m.group(1)
    return val.strip().lstrip("@").split("?")[0].split("/")[0].strip()


async def _stop_tiktok_listener_unlocked() -> None:
    global tiktok_task
    # Advance session_id FIRST so any old task / lingering callback is immediately ignored
    tiktok_state["session_id"] += 1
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
            await asyncio.wait_for(asyncio.shield(old_task), timeout=1.0)
        except (asyncio.CancelledError, asyncio.TimeoutError, Exception):
            pass


async def stop_tiktok_listener() -> None:
    async with _tiktok_lifecycle_lock:
        await _stop_tiktok_listener_unlocked()


async def start_tiktok_listener(username: str) -> None:
    global tiktok_task
    async with _tiktok_lifecycle_lock:
        prev_user = str(tiktok_state.get("username", "")).strip().lower()
        await _stop_tiktok_listener_unlocked()
        clean_username = _normalize_username(username)
        runtime_config["username"] = clean_username
        tiktok_state["username"] = clean_username
        if prev_user and clean_username.lower() != prev_user:
            # Clear stale chat events & notify overlays so old room chats never mix with the new room
            manager.event_history.clear()
            await manager.broadcast({"type": "clear"})
        if not clean_username or clean_username.lower() in {"your_tiktok_username", "changeme"}:
            tiktok_state["active"] = False
            tiktok_state["phase"] = "idle"
            tiktok_state["detail"] = "Preview mode (no @username)"
            return
        tiktok_state["session_id"] += 1
        my_session = tiktok_state["session_id"]
        tiktok_state["active"] = True
        tiktok_state["phase"] = "connecting"
        tiktok_state["detail"] = f"Connecting to @{clean_username}..."
        reconnect_interval = int(runtime_config.get("reconnect_interval", 15))
        tiktok_task = asyncio.create_task(tiktok_listener_loop(clean_username, reconnect_interval, my_session))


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
            # Keep connection open; reply to client keepalive pings so tunnels never drop idle sockets
            msg = await websocket.receive_text()
            if msg == "ping":
                await websocket.send_text('{"type":"pong"}')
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
