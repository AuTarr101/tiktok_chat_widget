let options = {};
let getMessageAlignment = () => options["alignMessages"] ?? "flex";
let hideAfter = () => options["hideAfter"] ?? 0;
let idleFadeAfter = () => {
  const v = options["idleFadeAfter"];
  if (v === undefined || v === null || v === "") return 15;
  return Math.max(0, Number(v) || 0);
};
let isIdleFadeEnabled = () => {
  if (options["idleFadeEnabled"] === false) return false;
  return idleFadeAfter() > 0;
};
let idleFadeTimer = null;

function wakeChatContainer() {
  if (idleFadeTimer) {
    clearTimeout(idleFadeTimer);
    idleFadeTimer = null;
  }
  $(".main-container").removeClass("chat-idle");
}

function resetIdleFadeTimer() {
  wakeChatContainer();
  if (!isIdleFadeEnabled()) return;
  const sec = idleFadeAfter();
  if (sec > 0) {
    idleFadeTimer = setTimeout(function () {
      idleFadeTimer = null;
      if (isIdleFadeEnabled() && $(".main-container > .message-row").length > 0) {
        $(".main-container").addClass("chat-idle");
      }
    }, sec * 1000);
  }
}
let getMessageLimit = () => options["messagesLimit"] ?? 0;
let animationSpeed = () => options["animationSpeed"] ?? 0;
let outAnimation = () => options["outAnimation"] ?? "none";
let inAnimation = () => options["inAnimation"] ?? "none";
let getIgnoredUsers = () =>
  (options["ignoredUsers"] || "").toLowerCase().replace(" ", "").split(",");

let isHidingCommands = () =>
  options["hideCommands"] == null
    ? true
    : options["hideCommands"] == "yes"
    ? true
    : false;
let isShowingFollowers = () => options["showFollows"] ?? false;
let isShowingTips = () => options["showTips"] ?? false;
let isShowingSubscriptions = () => options["showSubscriptions"] ?? false;
let isShowingRaids = () => options["showRaids"] ?? false;
let isShowingCheers = () => options["showCheers"] ?? false;
let minCheerRequirenment = () => options["minCheer"] ?? 0;
let minTipRequirenment = () => options["minTip"] ?? 0;
let minRaidRequirenment = () => options["minRaid"] ?? 0;
let eventMessage = (eventType) =>
  options[`${eventType}Message`] ?? "No message configured!";
let currencySide = () => options["currencySide"] ?? "left";
let currencySymbol = "$";

const DEFAULT_AVATAR =
  "https://cdn.streamelements.com/uploads/01kajzzegwhqr6e9ba68jdxqpj.png";

function uuidv4() {
  return "10000000-1000-4000-8000-100000000000".replace(/[018]/g, (c) =>
    (
      +c ^
      (crypto.getRandomValues(new Uint8Array(1))[0] & (15 >> (+c / 4)))
    ).toString(16)
  );
}

const DEBUG_OPTIONS = [
  "test_viewer",
  "test_streamer",
  "test_mod",
  "test_vip",
  "test_sub",
];
const DEBUG_USERSNAME = ["StarGazer", "Luna", "SakuraFan", "Pixel", "Blossom"];
const DEBUG_TEXT = [
  "This design is so cute! 🌸",
  "Can I get a shoutout?",
  "Love the vibes in here.",
  "Is this custom CSS?",
  "Hello from the other side! This is a really long message to test wrapping.",
];

let debugIndex = 0;

window.addEventListener("onEventReceived", function (obj) {
  if (!obj.detail.event) return;
  const listener = obj.detail.listener;
  const event = obj.detail;

  switch (listener) {
    case "message":
      handleMessageEvent(event);
      break;
    case "clear-chat":
      wakeChatContainer();
      $(".main-container > .message-row").each(function () {
        const t = $(this).data("hideTimer");
        if (t) clearTimeout(t);
      });
      $(".main-container").empty();
      return;
    case "delete-message":
      $(`.message-row[data-msgid=${event.event.msgId}]`).remove();
      return;
    case "delete-messages":
      $(`.message-row[data-sender=${event.event.userId}]`).remove();
      return;
    case "event:test":
      var index = DEBUG_OPTIONS.indexOf(event.event.value);
      if (index == -1) {
        var testEvent = prepareTestEvent();
        handleInteractionEvent(testEvent, event.event.value);
      } else {
        debugIndex = index;
        handleMessageEvent(null);
      }
      return;
    case "follower-latest":
      handleInteractionEvent(event, "follow");
      return;
    case "gift-latest":
      handleInteractionEvent(event, "gift");
      return;
    case "subscriber-latest":
      if (event.event.isCommunityGift) return;
      handleInteractionEvent(
        event,
        event.event.gifted
          ? "giftSubscribe"
          : event.event.bulkGifted
          ? "bulkSubscribe"
          : "subscribe"
      );
      return;
    case "raid-latest":
      handleInteractionEvent(event, "raid");
      return;
    case "cheer-latest":
      handleInteractionEvent(event, "cheer");
      return;
    case "tip-latest":
      handleInteractionEvent(event, "tip");
      return;
    default:
      return;
  }
});

window.addEventListener("onWidgetLoad", function (obj) {
  const fieldData = obj.detail.fieldData;
  options = fieldData;
  if (obj.detail.currency) currencySymbol = obj.detail.currency.symbol;
  applyDefaultStyling();
});

const FONT_STACKS = {
  "Quicksand":      '"Quicksand", "Noto Sans Thai", sans-serif',
  "Mali":           '"Mali", "Noto Sans Thai", sans-serif',
  "Itim":           '"Itim", "Noto Sans Thai", sans-serif',
  "Kanit":          '"Kanit", "Noto Sans Thai", sans-serif',
  "Baloo 2, Mali":  '"Baloo 2", "Mali", "Noto Sans Thai", sans-serif',
  "Nunito":         '"Nunito", "Noto Sans Thai", sans-serif',
  "Fredoka":        '"Fredoka", "Mali", "Noto Sans Thai", sans-serif',
  "Poppins":        '"Poppins", "Kanit", "Noto Sans Thai", sans-serif',
  "Segoe UI":       '"Segoe UI", "Leelawadee UI", "Noto Sans Thai", sans-serif',
};

function applyDefaultStyling() {
  const root = document.documentElement.style;

  // Font Size via CSS variable (persists for ALL existing AND all future incoming messages!)
  const fontSizePx = `${options["messageFontSize"] || 15}px`;
  root.setProperty("--message-font-size", fontSizePx);
  $(".message-content").css("font-size", "");

  $(".main-container").css("display", "flex");
  $(".main-container").css("flex-direction", "column");
  $(".main-container").css(
    "justify-content",
    options["alignMessages"] === "block" ? "flex-start" : "flex-end"
  );

  // Font Family (bundled locally via @font-face in style.css — works offline for English + Thai)
  const chosenFont = options["fontFamily"] || "Quicksand";
  const fontStack =
    FONT_STACKS[chosenFont] ||
    chosenFont
      .split(",")
      .map((f) => `"${f.trim()}"`)
      .join(", ") + ', "Noto Sans Thai", sans-serif';
  root.setProperty("--font-family", fontStack);

  // Animation Speed
  root.setProperty("--animate-duration", `${animationSpeed()}ms`);

  // Sync idle auto-fade timer (wakes briefly on style edits so changes are visible)
  if (!isIdleFadeEnabled()) {
    wakeChatContainer();
  } else if ($(".main-container > .message-row").length > 0) {
    resetIdleFadeTimer();
  }

  // --- MAP JSON OPTIONS TO CSS VARIABLES ---

  // Backgrounds & Text
  if (options["pillBackgroundColor"])
    root.setProperty("--pill-bg-color", options["pillBackgroundColor"]);
  if (options["pillTextColor"]) {
    root.setProperty("--pill-text-color", options["pillTextColor"]);
    $(".username").css(
      "color",
      options["viewerUsernameColor"] || options["pillTextColor"]
    );
  }
  if (options["alertBackgroundColor"])
    root.setProperty("--alert-bg-color", options["alertBackgroundColor"]);
  if (options["alertTextColor"])
    root.setProperty("--alert-text-color", options["alertTextColor"]);
  if (options["msgTextColor"])
    root.setProperty("--msg-text-color", options["msgTextColor"]);
  if (options["decoColor"])
    root.setProperty("--deco-color", options["decoColor"]);
  if (options["eventHighlightedColor"])
    root.setProperty("--event-highlight-color", options["eventHighlightedColor"]);
  if (options["background-color"])
    root.setProperty("--background-color", options["background-color"]);

  // Icons
  if (options["iconColorStreamer"])
    root.setProperty("--icon-streamer", options["iconColorStreamer"]);
  if (options["iconColorMod"])
    root.setProperty("--icon-mod", options["iconColorMod"]);
  if (options["iconColorVip"])
    root.setProperty("--icon-vip", options["iconColorVip"]);
  if (options["iconColorSub"])
    root.setProperty("--icon-sub", options["iconColorSub"]);

  // Trim excess messages immediately if messagesLimit was lowered
  const limit = getMessageLimit();
  if (limit > 0) {
    const excess =
      getMessageAlignment() === "block"
        ? $(`.message-row:nth-child(n+${limit + 1})`)
        : $(`.message-row:nth-last-child(n+${limit + 1})`);
    if (excess.length > 0) {
      excess.each(function () {
        removeMessageRow($(this), true);
      });
    }
  }
}

function shouldShowCheers(event) {
  return isShowingCheers() && event.event.amount >= minCheerRequirenment();
}
function shouldShowTips(event) {
  return isShowingTips() && event.event.amount >= minTipRequirenment();
}
function shouldShowRaids(event) {
  return isShowingRaids() && event.event.amount >= minRaidRequirenment();
}

function prepareTestEvent() {
  let result = {
    event: {
      displayName: DEBUG_USERSNAME[debugIndex],
      amount: options["eventTestAmount"],
      name: DEBUG_USERSNAME[debugIndex],
    },
  };
  debugIndex = (debugIndex + 1) % DEBUG_OPTIONS.length;
  return result;
}

function prepareTestMessage() {
  let result = { event: { data: { tags: {} } } };
  result.event.data.displayName = DEBUG_USERSNAME[debugIndex];
  result.event.data.text =
    DEBUG_TEXT[Math.floor(Math.random() * DEBUG_TEXT.length)];
  result.event.data.nick = DEBUG_USERSNAME[debugIndex];
  result.event.data.userId = Math.floor(9999999 * Math.random()) + "U";
  result.event.data.msgId = uuidv4();
  result.event.data.avatar = DEFAULT_AVATAR;

  // Simulate tags based on debug option
  result.event.data.tags.badges = "";
  if (DEBUG_OPTIONS[debugIndex] === "test_mod")
    result.event.data.tags.badges = "moderator/1,subscriber/0";
  if (DEBUG_OPTIONS[debugIndex] === "test_streamer")
    result.event.data.tags.badges = "broadcaster/1";
  if (DEBUG_OPTIONS[debugIndex] === "test_vip")
    result.event.data.tags.badges = "vip/1";
  if (DEBUG_OPTIONS[debugIndex] === "test_sub")
    result.event.data.tags.badges = "subscriber/1";

  result.event.data.badges = [];

  debugIndex = (debugIndex + 1) % DEBUG_OPTIONS.length;
  return result;
}

function shouldSkipMessage(eventData) {
  if (getIgnoredUsers().indexOf(eventData.nick) !== -1) return true;
  if (eventData.text.startsWith("!") && isHidingCommands()) return true;
  return false;
}

// *** CUSTOM BADGE LOGIC ***
function applyBadges(messageEventClone, eventData, event) {
  let badgesContainer = messageEventClone.find(".header-badges");

  if (isStreamer(event)) {
    badgesContainer.append(
      `<div class="badge-pill" style="padding: 4px 8px;"><i class="fa-solid fa-video"></i></div>`
    );
  }
  if (isMod(event)) {
    badgesContainer.append(
      `<div class="badge-pill" style="padding: 4px 8px;"><i class="fa-solid fa-shield-halved"></i></div>`
    );
  }
  if (isVip(event)) {
    badgesContainer.append(
      `<div class="badge-pill" style="padding: 4px 8px;"><i class="fa-solid fa-crown"></i></div>`
    );
  }
  if (isSub(event)) {
    badgesContainer.append(
      `<div class="badge-pill" style="padding: 4px 8px;"><i class="fa-solid fa-circle-check"></i></div>`
    );
  }
}

function applyUsername(messageEventClone, eventData, event) {
  messageEventClone.find(".username").text(eventData.displayName);

  // --- AVATAR LOGIC ---
  let avatarUrl =
    eventData.avatar || options["defaultAvatar"] || DEFAULT_AVATAR;

  if (isStreamer(event) && options["streamerAvatar"])
    avatarUrl = options["streamerAvatar"];
  else if (isMod(event) && options["modAvatar"])
    avatarUrl = options["modAvatar"];
  else if (isVip(event) && options["vipAvatar"])
    avatarUrl = options["vipAvatar"];
  else if (isSub(event) && options["subAvatar"])
    avatarUrl = options["subAvatar"];
  else if (options["defaultAvatar"]) avatarUrl = options["defaultAvatar"];

  messageEventClone
    .find(".avatar-img")
    .css("background-image", `url(${avatarUrl})`);

  // Coloring logic
  let usernameColor = options["viewerUsernameColor"];
  if (isStreamer(event)) usernameColor = options["streamerUsernameColor"];
  else if (isMod(event)) usernameColor = options["modUsernameColor"];
  else if (isVip(event)) usernameColor = options["vipUsernameColor"];
  else if (isSub(event)) usernameColor = options["subUsernameColor"];

  messageEventClone.find(".username").css("color", usernameColor);
}

function cloneMessageTemplate(eventData) {
  var templateContent = $("#message-event").html();
  var messageEventClone = $(templateContent).clone();
  messageEventClone.attr("data-sender", eventData.userId);
  messageEventClone.attr("data-msgid", eventData.msgId);
  return messageEventClone;
}

function cloneInteractiveEvent() {
  var templateContent = $("#interactive-event").html();
  return $(templateContent).clone();
}

function applyMessage(event, eventData, messageEventClone) {
  const message = event.event.renderedText ?? eventData.text;
  const messageSpan = messageEventClone.find(".message");
  messageSpan.append(message);
  replaceEmotes(messageEventClone);
}

function replaceEmotes(messageRow) {
  $(messageRow)
    .find(".emote")
    .each((e, emoteEl) => {
      const imageUrl = $(emoteEl).attr("srcset")
        ? $(emoteEl).attr("srcset").split(",")[1].slice(0, -2).trim()
        : $(emoteEl).attr("src");
      let img = $(`<img class="emote" src="${imageUrl}">`);
      $(emoteEl).replaceWith(img);
    });
}

function removeMessageRow($row, immediate) {
  if (!$row || $row.length === 0) return;
  const hideTimer = $row.data("hideTimer");
  if (hideTimer) {
    clearTimeout(hideTimer);
    $row.removeData("hideTimer");
  }
  const outAnim = outAnimation();
  if (immediate || !outAnim || outAnim === "none") {
    $row.remove();
    if ($(".main-container > .message-row").length === 0) wakeChatContainer();
    return;
  }
  if ($row.attr("data-exiting") === "1") return;
  $row.attr("data-exiting", "1");
  const inAnim = inAnimation();
  if (inAnim && inAnim !== "none") $row.removeClass(inAnim);
  $row.addClass(outAnim);
  const dur = Math.max(80, Number(animationSpeed()) || 400);
  setTimeout(function () {
    $row.remove();
    if ($(".main-container > .message-row").length === 0) wakeChatContainer();
  }, dur);
}

function attachMessage(message) {
  resetIdleFadeTimer();
  const limit = getMessageLimit();
  if (getMessageAlignment() == "block") {
    $(".main-container").prepend(message);
  } else {
    $(".main-container").append(message);
  }

  if (hideAfter() > 0) {
    const t = setTimeout(function () {
      removeMessageRow(message, false);
    }, hideAfter() * 1000);
    message.data("hideTimer", t);
  }

  if (limit > 0) {
    // Only count active (non-exiting) rows against the visible limit
    const activeRows = $(".main-container > .message-row:not([data-exiting='1'])");
    const overflow = activeRows.length - limit;
    if (overflow > 0) {
      const toRemove =
        getMessageAlignment() == "block"
          ? activeRows.slice(limit)
          : activeRows.slice(0, overflow);
      toRemove.each(function () {
        removeMessageRow($(this), false);
      });
    }
    // Hard DOM safety cap during extreme chat bursts so exiting nodes never pile up
    const allRows = $(".main-container > .message-row");
    const hardCap = limit + 6;
    if (allRows.length > hardCap) {
      const extra =
        getMessageAlignment() == "block"
          ? allRows.slice(hardCap)
          : allRows.slice(0, allRows.length - hardCap);
      extra.remove();
    }
  }
}

function handleMessageEvent(event) {
  if (event == null) event = prepareTestMessage();
  let eventData = event.event.data;
  if (shouldSkipMessage(eventData)) return;

  var messageEventClone = cloneMessageTemplate(eventData);
  applyMessage(event, eventData, messageEventClone);
  applyUsername(messageEventClone, eventData, event);
  applyBadges(messageEventClone, eventData, event);

  const inAnim = inAnimation();
  if (inAnim && inAnim !== "none") {
    messageEventClone.addClass(inAnim);
  }
  attachMessage(messageEventClone);
}

function handleInteractionEvent(event, eventType) {
  if (!shouldShowInteraction(eventType, event)) return;
  const eventClone = cloneInteractiveEvent();

  const giftName = event.event.giftName || "Gift";
  const badgeLabel =
    eventType === "gift"
      ? `${giftName}`.toUpperCase()
      : eventType.toUpperCase();
  eventClone.find(".event-type-label").text(badgeLabel);

  let templateMsg =
    eventType === "gift"
      ? options["giftMessage"] ||
        options["tipMessage"] ||
        "Thank you {user} for sending {amount}x {gift}!"
      : eventMessage(eventType);
  let displayName = event.event.displayName || event.event.name;
  let amount = event.event.amount ?? 1;
  let msg = GetInteractiveEventMessage(
    displayName,
    amount,
    eventType,
    templateMsg,
    giftName
  );

  // --- EVENT AVATAR LOGIC (existing art assets only) ---
  let eventAvatarUrl = options["defaultAvatar"] || DEFAULT_AVATAR;

  if (eventType === "follow" && options["followAvatar"])
    eventAvatarUrl = options["followAvatar"];
  else if (eventType === "gift" && options["tipAvatar"])
    eventAvatarUrl = options["tipAvatar"];
  else if (eventType === "subscribe" && options["subEventAvatar"])
    eventAvatarUrl = options["subEventAvatar"];
  else if (eventType === "giftSubscribe" && options["giftSubAvatar"])
    eventAvatarUrl = options["giftSubAvatar"];
  else if (eventType === "bulkSubscribe" && options["giftSubAvatar"])
    eventAvatarUrl = options["giftSubAvatar"];
  else if (eventType === "tip" && options["tipAvatar"])
    eventAvatarUrl = options["tipAvatar"];
  else if (eventType === "cheer" && options["cheerAvatar"])
    eventAvatarUrl = options["cheerAvatar"];
  else if (eventType === "raid" && options["raidAvatar"])
    eventAvatarUrl = options["raidAvatar"];

  eventClone
    .find(".avatar-img")
    .css("background-image", `url(${eventAvatarUrl})`);

  eventClone.find(".message").html(msg);
  const inAnim = inAnimation();
  if (inAnim && inAnim !== "none") {
    eventClone.addClass(inAnim);
  }
  attachMessage(eventClone);
}

function shouldShowInteraction(eventType, event) {
  if (eventType == "follow" && !isShowingFollowers()) return false;
  if (eventType == "gift" && !isShowingTips()) return false;
  if (
    ["giftSubscribe", "bulkSubscribe", "subscribe"].includes(eventType) &&
    !isShowingSubscriptions()
  )
    return false;
  if (eventType == "raid" && !shouldShowRaids(event)) return false;
  if (eventType == "cheer" && !shouldShowCheers(event)) return false;
  if (eventType == "tip" && !shouldShowTips(event)) return false;
  return true;
}

function GetInteractiveEventMessage(
  displayName,
  amount,
  eventType,
  templateMsg,
  giftName
) {
  const highlightStyle = "color: var(--event-highlight-color); font-weight: bold;";
  const highlightedUser = `<span style='${highlightStyle}'>${displayName}</span>`;
  const highlightedGift = `<span style='${highlightStyle}'>${giftName || "Gift"}</span>`;
  let highlightedAmount = amount;

  if (eventType == "tip") {
    const formattedAmount = `${
      currencySide() === "left" ? currencySymbol : ""
    }${amount}${currencySide() === "right" ? currencySymbol : ""}`;
    highlightedAmount = `<span style='${highlightStyle}'>${formattedAmount}</span>`;
  } else {
    highlightedAmount = `<span style='${highlightStyle}'>${amount}</span>`;
  }
  return templateMsg
    .replace("{user}", highlightedUser)
    .replace("{amount}", highlightedAmount)
    .replace("{gift}", highlightedGift);
}

// StreamElements Tag Checks
function isMod(event) {
  return (
    event.event.data.tags.badges &&
    event.event.data.tags.badges.includes("moderator")
  );
}
function isStreamer(event) {
  return (
    event.event.data.tags.badges &&
    event.event.data.tags.badges.includes("broadcaster")
  );
}
function isVip(event) {
  return (
    event.event.data.tags.badges && event.event.data.tags.badges.includes("vip")
  );
}
function isSub(event) {
  return (
    event.event.data.tags.badges &&
    event.event.data.tags.badges.includes("subscriber")
  );
}
