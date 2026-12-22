(function () {
  "use strict";

  const FALLBACK_FIELD_DATA = {
    minTip: 1,
    minRaid: 5,
    minCheer: 300,
    showTips: true,
    decoColor: "#fefeff",
    hideAfter: 0,
    idleFadeEnabled: true,
    idleFadeAfter: 15,
    modAvatar: "https://cdn.streamelements.com/uploads/01kb54rm2ym9a3y4vf7a77avtw.png",
    showRaids: true,
    subAvatar: "https://cdn.streamelements.com/uploads/01kb54rm3596z7b9kg1jtgt2ha.png",
    tipAvatar: "https://cdn.streamelements.com/uploads/01kb54rm38hg6fkk06v5azspzb.png",
    vipAvatar: "https://cdn.streamelements.com/uploads/01kb54rm38hg6fkk06v5azspzb.png",
    raidAvatar: "https://cdn.streamelements.com/uploads/01kb54rm3dh4ep17gtpf6gxzf1.png",
    showCheers: true,
    giftMessage: "Thank you {user} for sending {amount}x {gift}!",
    tipMessage: "Thank you {user} for sending {amount}x {gift}!",
    widgetName: "Template",
    fontFamily: "Quicksand",
    cheerAvatar: "https://cdn.streamelements.com/uploads/01kb54rm3596z7b9kg1jtgt2ha.png",
    inAnimation: "animate__fadeInUp",
    raidMessage: "{user} is raiding with {amount} people!",
    showFollows: true,
    cheerMessage: "Thank you {user} for sending {amount}x {gift}!",
    currencySide: "left",
    followAvatar: "https://cdn.streamelements.com/uploads/01kb54rm33md5bfy48nrjja242.png",
    hideCommands: "yes",
    iconColorMod: "#999999",
    iconColorSub: "#848796",
    iconColorVip: "#edbadc",
    ignoredUsers: "StreamElements,OtherBot",
    msgTextColor: "#ffffff",
    outAnimation: "animate__fadeOutUp",
    alignMessages: "flex",
    defaultAvatar: "https://cdn.streamelements.com/uploads/01kb54rm2vhxa2hxk4wzs6d7dw.png",
    followMessage: "Thank you {user}, for the follow!",
    giftSubAvatar: "https://cdn.streamelements.com/uploads/01kb54rm33j0yr8j21hdex5kp5.png",
    messagesLimit: 7,
    pillTextColor: "#7b7f99",
    alertTextColor: "#7b7f99",
    animationSpeed: 600,
    streamerAvatar: "https://cdn.streamelements.com/uploads/01kb54rm3bgv4nk2k7yn5f1ygm.png",
    subEventAvatar: "https://cdn.streamelements.com/uploads/01kb54rm3dh4ep17gtpf6gxzf1.png",
    eventTestAmount: 100,
    messageFontSize: 15,
    "background-color": "rgba(255, 189, 134, 0)",
    modUsernameColor: "#848796",
    subUsernameColor: "#848796",
    subscribeMessage: "Thank you {user}, for subscribing!",
    vipUsernameColor: "#848796",
    iconColorStreamer: "#edbadc",
    showSubscriptions: true,
    pillBackgroundColor: "#E0E5FF",
    viewerUsernameColor: "#848796",
    alertBackgroundColor: "#cad1f0",
    bulkSubscribeMessage: "Thank you {user}, for gifting {amount} subscriptions!",
    giftSubscribeMessage: "Thank you {user}, for gifting a subscription!",
    eventHighlightedColor: "#edbadc",
    streamerUsernameColor: "#848796",
  };

  let reconnectDelayMs = 1500;
  const MAX_RECONNECT_DELAY_MS = 15000;
  let ws = null;
  let reconnectTimer = null;
  let pingInterval = null;
  let pongTimeout = null;
  let hasConnectedOnce = false;
  const seenMsgIds = new Set();
  const seenMsgQueue = [];
  const MAX_SEEN_IDS = 200;

  function isDuplicateClientMsg(msgId) {
    if (!msgId) return false;
    if (seenMsgIds.has(msgId)) return true;
    seenMsgIds.add(msgId);
    seenMsgQueue.push(msgId);
    while (seenMsgQueue.length > MAX_SEEN_IDS) {
      seenMsgIds.delete(seenMsgQueue.shift());
    }
    return false;
  }

  function stopKeepalive() {
    if (pingInterval) {
      clearInterval(pingInterval);
      pingInterval = null;
    }
    if (pongTimeout) {
      clearTimeout(pongTimeout);
      pongTimeout = null;
    }
  }

  async function loadAndDispatchFields() {
    let fieldData = FALLBACK_FIELD_DATA;
    try {
      const response = await fetch("fields.json", { cache: "no-store" });
      if (response.ok) {
        const loaded = await response.json();
        fieldData = Object.assign({}, FALLBACK_FIELD_DATA, loaded);
      }
    } catch (err) {
      console.warn("[bridge] Could not load fields.json, using defaults:", err);
    }
    dispatchWidgetLoad(fieldData);
  }

  function escapeHtml(str) {
    return String(str ?? "")
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;")
      .replace(/'/g, "&#39;");
  }

  function generateMsgId() {
    if (window.crypto && typeof window.crypto.randomUUID === "function") {
      return window.crypto.randomUUID();
    }
    return "msg-" + Date.now() + "-" + Math.random().toString(16).slice(2);
  }

  function buildStreamElementsEvent(payload) {
    // Support interaction alerts (follow, subscribe, tip, etc.) if sent by backend
    if (payload.type && payload.type !== "comment") {
      const displayName = escapeHtml(payload.nickname || payload.username || "Viewer");
      const listenerMap = {
        follow: "follower-latest",
        gift: "gift-latest",
        subscribe: "subscriber-latest",
        tip: "gift-latest",
        cheer: "cheer-latest",
        raid: "raid-latest",
      };
      const listener = listenerMap[payload.type];
      if (listener) {
        return {
          listener: listener,
          event: {
            name: payload.username || displayName,
            displayName: displayName,
            giftName: escapeHtml(payload.giftName || "Gift"),
            amount: payload.amount ?? 1,
            gifted: Boolean(payload.gifted),
            bulkGifted: Boolean(payload.bulkGifted),
            isCommunityGift: Boolean(payload.isCommunityGift),
          },
        };
      }
    }

    // Standard chat message matching StreamElements "message" schema
    const badgeTokens = [];
    const badgesArray = [];

    if (payload.isStreamer) {
      badgeTokens.push("broadcaster/1");
      badgesArray.push({ type: "broadcaster", version: "1", url: "" });
    }
    if (payload.isMod) {
      badgeTokens.push("moderator/1");
      badgesArray.push({ type: "moderator", version: "1", url: "" });
    }
    if (payload.isVip) {
      badgeTokens.push("vip/1");
      badgesArray.push({ type: "vip", version: "1", url: "" });
    }
    if (payload.isSub) {
      badgeTokens.push("subscriber/1");
      badgesArray.push({ type: "subscriber", version: "1", url: "" });
    }

    const nick = String(payload.username || "viewer").toLowerCase();
    const displayName = String(payload.nickname || payload.username || "Viewer");
    const displayColor = payload.color || "#848796";
    const text = String(payload.text ?? "");
    const msgId = String(payload.msgId || generateMsgId());
    const userId = String(payload.userId || nick);

    return {
      listener: "message",
      event: {
        service: "tiktok",
        renderedText: escapeHtml(text),
        data: {
          time: Date.now(),
          tags: {
            badges: badgeTokens.join(","),
            color: displayColor,
            "display-name": displayName,
            id: msgId,
            mod: payload.isMod ? "1" : "0",
            subscriber: payload.isSub ? "1" : "0",
            "user-id": userId,
          },
          nick: nick,
          userId: userId,
          displayName: displayName,
          displayColor: displayColor,
          badges: badgesArray,
          channel: payload.channel || "tiktok",
          text: text,
          isAction: false,
          emotes: [],
          msgId: msgId,
          avatar: payload.avatar || "",
        },
      },
    };
  }

  function dispatchWidgetLoad(fieldData) {
    window.dispatchEvent(
      new CustomEvent("onWidgetLoad", {
        detail: {
          channel: {
            username: "tiktok",
            apiToken: "",
            id: "tiktok-local",
            providerId: "tiktok-local",
            avatar: "",
          },
          currency: {
            code: "USD",
            name: "US Dollar",
            symbol: "$",
          },
          fieldData: fieldData,
          recents: [],
        },
      })
    );
  }

  function connectWebSocket() {
    if (reconnectTimer) {
      clearTimeout(reconnectTimer);
      reconnectTimer = null;
    }
    stopKeepalive();

    if (ws && (ws.readyState === WebSocket.OPEN || ws.readyState === WebSocket.CONNECTING)) {
      return;
    }

    const protocol = location.protocol === "https:" ? "wss:" : "ws:";
    const wsUrl = `${protocol}//${location.host}/ws`;

    let socket;
    try {
      socket = new WebSocket(wsUrl);
      ws = socket;
    } catch (err) {
      console.error("[bridge] WebSocket init failed:", err);
      scheduleReconnect();
      return;
    }

    socket.addEventListener("open", function () {
      if (ws !== socket) return;
      console.info("[bridge] Connected to", wsUrl);
      reconnectDelayMs = 1500;
      if (hasConnectedOnce) {
        // Re-sync customizations if anything changed while briefly disconnected
        loadAndDispatchFields();
      }
      hasConnectedOnce = true;

      // Send keepalive ping every 25s so Cloudflare/lhr.life tunnels never drop idle sockets
      stopKeepalive();
      pingInterval = setInterval(function () {
        if (ws !== socket || socket.readyState !== WebSocket.OPEN) {
          stopKeepalive();
          return;
        }
        try {
          socket.send("ping");
          if (pongTimeout) clearTimeout(pongTimeout);
          pongTimeout = setTimeout(function () {
            console.warn("[bridge] Keepalive pong timed out; reconnecting...");
            try { socket.close(); } catch (_) {}
          }, 10000);
        } catch (_) {
          try { socket.close(); } catch (__) {}
        }
      }, 25000);
    });

    socket.addEventListener("message", function (event) {
      if (ws !== socket) return;
      try {
        const payload = JSON.parse(event.data);
        if (!payload) return;
        if (payload.type === "pong") {
          if (pongTimeout) {
            clearTimeout(pongTimeout);
            pongTimeout = null;
          }
          return;
        }
        if (payload.type === "clear") {
          seenMsgIds.clear();
          seenMsgQueue.length = 0;
          window.dispatchEvent(
            new CustomEvent("onEventReceived", { detail: { listener: "clear-chat", event: {} } })
          );
          return;
        }
        if (payload.type === "config_update" && payload.fieldData) {
          const merged = Object.assign({}, FALLBACK_FIELD_DATA, payload.fieldData);
          dispatchWidgetLoad(merged);
          return;
        }
        if (payload.msgId && isDuplicateClientMsg(String(payload.msgId))) {
          return;
        }
        const seEvent = buildStreamElementsEvent(payload);
        window.dispatchEvent(
          new CustomEvent("onEventReceived", { detail: seEvent })
        );
      } catch (err) {
        console.error("[bridge] Failed to handle message:", err);
      }
    });

    socket.addEventListener("close", function () {
      if (ws !== socket) return;
      ws = null;
      stopKeepalive();
      console.warn("[bridge] WebSocket closed. Reconnecting...");
      scheduleReconnect();
    });

    socket.addEventListener("error", function (err) {
      if (ws !== socket) return;
      console.error("[bridge] WebSocket error:", err);
      if (socket.readyState !== WebSocket.CLOSED) {
        try { socket.close(); } catch (_) {}
      }
    });
  }

  function scheduleReconnect() {
    if (reconnectTimer) return;
    reconnectTimer = setTimeout(function () {
      reconnectTimer = null;
      connectWebSocket();
    }, reconnectDelayMs);
    reconnectDelayMs = Math.min(reconnectDelayMs * 1.5, MAX_RECONNECT_DELAY_MS);
  }

  async function init() {
    await loadAndDispatchFields();
    connectWebSocket();
  }

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", init);
  } else {
    init();
  }
})();
