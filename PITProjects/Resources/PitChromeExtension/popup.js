const statusPill = document.getElementById("statusPill");
const statusText = document.getElementById("statusText");
const destName = document.getElementById("destName");
const syncCount = document.getElementById("syncCount");
const autoSyncToggle = document.getElementById("autoSyncToggle");
const autoSyncXHSToggle = document.getElementById("autoSyncXHSToggle");
const saveCurrentBtn = document.getElementById("saveCurrentBtn");
const feedbackEl = document.getElementById("feedback");

async function init() {
  const stored = await chrome.storage.local.get({
    autoSyncXBookmarks: true,
    autoSyncXHSShare: true,
  });
  autoSyncToggle.checked = stored.autoSyncXBookmarks !== false;
  autoSyncXHSToggle.checked = stored.autoSyncXHSShare !== false;

  autoSyncToggle.addEventListener("change", () => {
    chrome.storage.local.set({ autoSyncXBookmarks: autoSyncToggle.checked });
  });
  autoSyncXHSToggle.addEventListener("change", () => {
    chrome.storage.local.set({ autoSyncXHSShare: autoSyncXHSToggle.checked });
  });

  chrome.runtime.sendMessage({ type: "PIT_PING" }, (res) => {
    if (chrome.runtime.lastError || !res || !res.ok) {
      statusPill.classList.remove("online");
      statusText.textContent = "pit 未运行";
      destName.textContent = "请先打开 pit";
      saveCurrentBtn.disabled = true;
      return;
    }
    statusPill.classList.add("online");
    statusText.textContent = "已连接";
    destName.textContent = res.destination || "默认集合";
    syncCount.textContent = `${res.syncedCount || 0} 条`;
    saveCurrentBtn.disabled = false;
  });

  saveCurrentBtn.addEventListener("click", async () => {
    saveCurrentBtn.disabled = true;
    feedbackEl.className = "feedback";
    feedbackEl.textContent = "正在存入…";

    const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
    if (!tab || !tab.url || !/^https?:\/\//i.test(tab.url)) {
      feedbackEl.className = "feedback err";
      feedbackEl.textContent = "当前页面不支持收藏";
      saveCurrentBtn.disabled = false;
      return;
    }

    chrome.runtime.sendMessage(
      {
        type: "PIT_CAPTURE",
        payload: {
          url: tab.url,
          source: "popup",
          title: tab.title || tab.url,
        },
      },
      (res) => {
        saveCurrentBtn.disabled = false;
        if (chrome.runtime.lastError || !res || !res.ok) {
          feedbackEl.className = "feedback err";
          feedbackEl.textContent = res?.error || "存入失败，请检查 pit 是否正在运行";
          return;
        }
        const dest = res.destination || "pit";
        feedbackEl.className = "feedback";
        feedbackEl.textContent = res.status === "duplicate"
          ? `✓ 已在「${dest}」中`
          : `✓ 已存入「${dest}」`;
        if (typeof res.syncedCount === "number") {
          syncCount.textContent = `${res.syncedCount} 条`;
        }
      }
    );
  });
}

init();
