const DEFAULT_PORT = 47891;
let cachedConfig = null;

async function loadConfig() {
  if (cachedConfig) return cachedConfig;
  try {
    const res = await fetch(chrome.runtime.getURL("config.json"));
    if (res.ok) {
      const json = await res.json();
      cachedConfig = {
        port: Number(json.port) || DEFAULT_PORT,
        token: typeof json.token === "string" ? json.token : "",
      };
      return cachedConfig;
    }
  } catch {
    // Fallback if config.json has not been generated yet
  }
  return { port: DEFAULT_PORT, token: "" };
}

async function getSettings() {
  const stored = await chrome.storage.local.get({
    autoSyncXBookmarks: true,
    autoSyncXHSShare: true,
  });
  return {
    autoSyncXBookmarks: stored.autoSyncXBookmarks !== false,
    autoSyncXHSShare: stored.autoSyncXHSShare !== false,
  };
}

async function pingPit() {
  const cfg = await loadConfig();
  const base = `http://127.0.0.1:${cfg.port}`;
  try {
    const res = await fetch(`${base}/api/v1/ping`, {
      method: "GET",
      headers: cfg.token ? { "X-Pit-Token": cfg.token } : {},
    });
    if (!res.ok) return { ok: false, error: `HTTP ${res.status}` };
    return await res.json();
  } catch {
    return { ok: false, error: "pit 未运行" };
  }
}

async function captureToPit(payload) {
  const cfg = await loadConfig();
  const base = `http://127.0.0.1:${cfg.port}`;
  try {
    const res = await fetch(`${base}/api/v1/capture`, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        ...(cfg.token ? { "X-Pit-Token": cfg.token } : {}),
      },
      body: JSON.stringify(payload),
    });
    const data = await res.json().catch(() => ({}));
    if (!res.ok || !data.ok) {
      return {
        ok: false,
        error: data.error || `HTTP ${res.status}`,
      };
    }
    flashBadge("✓", "#22c55e");
    return data;
  } catch {
    flashBadge("!", "#ef4444");
    return {
      ok: false,
      error: "未连接到本地 pit，请先打开 pit 应用",
    };
  }
}

let badgeTimer = null;
function flashBadge(text, color) {
  chrome.action.setBadgeText({ text });
  chrome.action.setBadgeBackgroundColor({ color });
  clearTimeout(badgeTimer);
  badgeTimer = setTimeout(() => {
    chrome.action.setBadgeText({ text: "" });
  }, 2400);
}

async function injectIntoOpenTabs() {
  try {
    const xTabs = await chrome.tabs.query({
      url: ["https://x.com/*", "https://twitter.com/*"],
    });
    for (const tab of xTabs) {
      if (tab.id) {
        chrome.scripting
          .executeScript({ target: { tabId: tab.id }, files: ["content-x.js"] })
          .catch(() => {});
      }
    }
    const xhsTabs = await chrome.tabs.query({
      url: ["https://www.xiaohongshu.com/*", "https://xiaohongshu.com/*"],
    });
    for (const tab of xhsTabs) {
      if (tab.id) {
        chrome.scripting
          .executeScript({ target: { tabId: tab.id }, files: ["content-xhs.js"] })
          .catch(() => {});
      }
    }
  } catch {
    // ignore if scripting not available
  }
}

chrome.runtime.onInstalled.addListener(() => {
  pingPit();
  injectIntoOpenTabs();
});

chrome.runtime.onStartup.addListener(() => {
  pingPit();
  injectIntoOpenTabs();
});

// Announce immediately when service worker wakes up
pingPit();

chrome.runtime.onMessage.addListener((message, _sender, sendResponse) => {
  if (!message || typeof message.type !== "object" && typeof message.type !== "string") {
    return false;
  }

  if (message.type === "PIT_PING") {
    pingPit().then(sendResponse);
    return true;
  }

  if (message.type === "PIT_CAPTURE") {
    (async () => {
      const src = message.payload?.source;
      if (src === "x_bookmark" || src === "xhs_share") {
        const settings = await getSettings();
        if (src === "x_bookmark" && !settings.autoSyncXBookmarks) {
          sendResponse({ ok: false, skipped: true });
          return;
        }
        if (src === "xhs_share" && !settings.autoSyncXHSShare) {
          sendResponse({ ok: false, skipped: true });
          return;
        }
      }
      const result = await captureToPit(message.payload);
      sendResponse(result);
    })();
    return true;
  }

  return false;
});
