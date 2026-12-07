(() => {
  if (window.__pitXHSShareInstalled) return;
  window.__pitXHSShareInstalled = true;

  const recentCaptures = new Map();

  function getActiveNoteContainer() {
    return (
      document.querySelector("#noteContainer") ||
      document.querySelector(".note-detail-mask .note-container") ||
      document.querySelector(".note-detail-mask") ||
      document.querySelector(".note-container") ||
      document.querySelector("main") ||
      document.body
    );
  }

  function extractNoteId(urlStr) {
    try {
      const u = new URL(urlStr);
      const m = u.pathname.match(/\/(?:explore|discovery\/item|user\/profile\/[^/]+)\/([a-f0-9]{20,32})/i);
      return m ? m[1] : "";
    } catch {
      return "";
    }
  }

  function isShareButtonTarget(target) {
    if (!(target instanceof Element)) return false;

    // Ignore clicks inside the QR canvas or text inputs
    if (target.closest("input, textarea, .qrcode, .qr-code, canvas")) return false;

    // 1. Direct known Xiaohongshu share wrapper / class names / attributes
    const shareWrapper = target.closest(
      '.share-wrapper, .share-icon-container, .share-btn, [class*="share-wrapper"], [class*="share-icon"], [class*="share-btn"], [aria-label*="分享"], [title*="分享"], [aria-label*="复制链接"]'
    );
    if (shareWrapper) return true;

    // 2. Structural match inside the note bottom interact bar (immune to Vue class renames!):
    // In XHS note detail/modal, the interact bar holds: like + collect + chat + share (4th icon button).
    const interactBar = target.closest(
      '.interact-container, .engage-bar, .engage-bar-style, .buttons, .bottom-container'
    );
    if (interactBar) {
      // Exclude like, collect, chat, and comment input
      if (target.closest('.like-wrapper, .collect-wrapper, .chat-wrapper, .comment-inner-container, .content-edit, [class*="like-"], [class*="collect-"], [class*="chat-"]')) {
        return false;
      }

      // Check SVG <use> href or ancestor class hint
      const clickable = target.closest("button, span, a, div");
      if (clickable) {
        const useEl = clickable.querySelector("svg use") || target.closest("svg")?.querySelector("use");
        if (useEl) {
          const href = (useEl.getAttribute("href") || useEl.getAttribute("xlink:href") || "").toLowerCase();
          if (href.includes("share") || href.includes("link") || href.includes("copy") || href.includes("forward")) {
            return true;
          }
        }
        let cur = target;
        while (cur && cur !== interactBar) {
          const cls = typeof cur.className === "string" ? cur.className.toLowerCase() : "";
          if (cls.includes("share")) return true;
          cur = cur.parentElement;
        }
        // Fallback: if this bar contains like/collect/chat and the user clicked an icon/svg button
        // that is NOT like/collect/chat/input, it is the share (🔗) button!
        const hasOtherEngageButtons = Boolean(
          interactBar.querySelector('.like-wrapper, .collect-wrapper, .chat-wrapper')
        );
        if (hasOtherEngageButtons && (target.closest("svg") || clickable.querySelector("svg"))) {
          return true;
        }
      }
    }

    return false;
  }

  function normalizeXHSImage(raw) {
    if (!raw || typeof raw !== "string") return "";
    let src = raw.trim();
    if (!src || src.startsWith("data:") || src.startsWith("blob:")) return "";
    if (src.startsWith("//")) src = "https:" + src;
    if (src.startsWith("http://")) src = "https://" + src.slice(7);
    if (src.includes("avatar") || src.includes("picasso-static") || src.includes("fe-platform")) return "";
    return src;
  }

  function extractNotePayload() {
    const url = window.location.href;
    const noteId = extractNoteId(url);
    const container = getActiveNoteContainer();
    if (!container) return null;
    if (!noteId && !document.querySelector("#noteContainer, .note-detail-mask, .note-container")) {
      return null;
    }

    // Title
    const titleEl =
      container.querySelector("#detail-title") ||
      container.querySelector(".note-content .title") ||
      container.querySelector(".title");
    const title = (titleEl?.innerText || document.title || "")
      .replace(/\s*[-–—]\s*小红书\s*$/i, "")
      .trim();

    // Description / full text
    const descEl =
      container.querySelector("#detail-desc .note-text") ||
      container.querySelector("#detail-desc") ||
      container.querySelector(".note-content .desc") ||
      container.querySelector(".desc");
    const text = (descEl?.innerText || "").trim();

    // Author
    const authorEl =
      container.querySelector(".author-wrapper .username") ||
      container.querySelector(".author-container .username") ||
      container.querySelector(".author-wrapper .name") ||
      container.querySelector(".username");
    const author = (authorEl?.innerText || "").trim();

    // Media: all gallery slides + video poster
    const images = [];
    const seen = new Set();

    const imgCandidates = container.querySelectorAll(
      ".swiper-slide:not(.swiper-slide-duplicate) img, .note-slider-img, .media-container img, .slider-container img, .img-container img"
    );
    for (const img of imgCandidates) {
      if (img.closest(".author-wrapper, .comment-item, .comments-container, .qrcode, .share-wrapper")) continue;
      const candidate = normalizeXHSImage(img.currentSrc || img.src || img.getAttribute("src") || "");
      if (candidate && !seen.has(candidate)) {
        seen.add(candidate);
        images.push(candidate);
      }
    }

    // Also check CSS background-image slides (Xiaohongshu sometimes renders gallery slides with background-image)
    if (images.length === 0) {
      const bgSlides = container.querySelectorAll(".swiper-slide:not(.swiper-slide-duplicate) [style*='background-image']");
      for (const el of bgSlides) {
        const bg = el.style?.backgroundImage || "";
        const m = bg.match(/url\(["']?([^"')]+)["']?\)/i);
        if (m) {
          const candidate = normalizeXHSImage(m[1]);
          if (candidate && !seen.has(candidate)) {
            seen.add(candidate);
            images.push(candidate);
          }
        }
      }
    }

    const videoEl = container.querySelector("video");
    const hasVideo = Boolean(videoEl || container.querySelector(".player-container, .xgplayer"));
    let poster = "";
    if (videoEl?.poster) {
      poster = normalizeXHSImage(videoEl.poster);
    }
    if (!poster && hasVideo) {
      const posterEl = container.querySelector(".xgplayer-poster, .video-poster");
      const bg = posterEl ? getComputedStyle(posterEl).backgroundImage : "";
      const m = bg.match(/url\(["']?([^"')]+)["']?\)/i);
      if (m) poster = normalizeXHSImage(m[1]);
    }
    if (!poster && images.length > 0) {
      poster = images[0];
    }

    return {
      url,
      source: "xhs_share",
      title: title || (text ? text.split("\n")[0].slice(0, 72) : "小红书笔记"),
      author,
      handle: "",
      text,
      images: images.slice(0, 12),
      poster,
      hasVideo,
    };
  }

  // Sleek dark-glass micro toast matching pit
  let toastEl = null;
  let toastTimer = null;

  function showPageToast(text, isError = false) {
    if (!toastEl) {
      toastEl = document.createElement("div");
      toastEl.id = "pit-xhs-sync-toast";
      Object.assign(toastEl.style, {
        position: "fixed",
        right: "20px",
        bottom: "22px",
        zIndex: "2147483647",
        display: "flex",
        alignItems: "center",
        gap: "8px",
        padding: "9px 14px",
        borderRadius: "999px",
        background: "rgba(18, 20, 26, 0.88)",
        backdropFilter: "blur(18px) saturate(160%)",
        WebkitBackdropFilter: "blur(18px) saturate(160%)",
        border: "1px solid rgba(255, 255, 255, 0.14)",
        boxShadow: "0 10px 28px rgba(0, 0, 0, 0.38)",
        color: "#f3f5f8",
        fontFamily: '-apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", sans-serif',
        fontSize: "12.5px",
        fontWeight: "500",
        letterSpacing: "-0.01em",
        pointerEvents: "none",
        opacity: "0",
        transform: "translateY(8px) scale(0.97)",
        transition: "opacity 160ms ease, transform 180ms cubic-bezier(0.22, 1, 0.36, 1)",
      });
      document.documentElement.appendChild(toastEl);
    }

    const dotColor = isError ? "#f87171" : "#34d399";
    const icon = isError ? "!" : "✓";
    toastEl.innerHTML = "";

    const badge = document.createElement("span");
    badge.textContent = icon;
    Object.assign(badge.style, {
      width: "17px",
      height: "17px",
      borderRadius: "999px",
      background: dotColor,
      color: "#0b0d11",
      fontSize: "11px",
      fontWeight: "800",
      display: "inline-flex",
      alignItems: "center",
      justifyContent: "center",
      flexShrink: "0",
    });

    const label = document.createElement("span");
    label.textContent = text;
    toastEl.appendChild(badge);
    toastEl.appendChild(label);

    requestAnimationFrame(() => {
      toastEl.style.opacity = "1";
      toastEl.style.transform = "translateY(0) scale(1)";
    });

    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => {
      if (toastEl) {
        toastEl.style.opacity = "0";
        toastEl.style.transform = "translateY(8px) scale(0.97)";
      }
    }, 2400);
  }

  function handleShareClick(event) {
    if (!isShareButtonTarget(event.target)) return;

    const payload = extractNotePayload();
    if (!payload) return;

    const dedupeKey = extractNoteId(payload.url) || payload.url;
    const now = Date.now();
    const prev = recentCaptures.get(dedupeKey) || 0;
    if (now - prev < 1800) return;
    recentCaptures.set(dedupeKey, now);

    chrome.runtime.sendMessage({ type: "PIT_CAPTURE", payload }, (response) => {
      if (chrome.runtime.lastError) return;
      if (!response || response.skipped) return;
      if (response.ok) {
        const dest = response.destination || "pit";
        const msg = response.status === "duplicate"
          ? `pit · 已在「${dest}」中`
          : `pit · 已存入「${dest}」`;
        showPageToast(msg, false);
      } else {
        showPageToast(`pit · ${response.error || "同步失败"}`, true);
      }
    });
  }

  // Listen on window in capture phase so Vue's @click.stop never blocks us
  window.addEventListener("click", handleShareClick, true);
})();
