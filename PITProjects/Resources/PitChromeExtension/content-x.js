(() => {
  if (window.__pitXBookmarkInstalled) return;
  window.__pitXBookmarkInstalled = true;

  const recentCaptures = new Map();

  function cleanStatusUrl(rawHref) {
    if (!rawHref) return "";
    try {
      const u = new URL(rawHref, window.location.origin);
      const match = u.pathname.match(/^\/([^/]+)\/status\/(\d+)/);
      if (match) {
        return `https://x.com/${match[1]}/status/${match[2]}`;
      }
      if (/^\/i\/web\/status\/(\d+)/.test(u.pathname)) {
        const id = u.pathname.match(/status\/(\d+)/)?.[1];
        if (id) return `https://x.com/i/status/${id}`;
      }
    } catch {
      // ignore invalid URL
    }
    return "";
  }

  function upgradeTwitterImageUrl(src) {
    if (!src || !src.includes("pbs.twimg.com")) return "";
    if (src.includes("/profile_images/") || src.includes("/emoji/")) return "";
    try {
      const u = new URL(src);
      if (u.pathname.includes("/media/")) {
        u.searchParams.set("name", "large");
      }
      return u.toString();
    } catch {
      return src;
    }
  }

  function extractTweetText(article) {
    if (!article) return "";
    const textNodes = article.querySelectorAll('[data-testid="tweetText"]');
    // First tweetText inside the article belongs to the primary tweet (not quoted tweet)
    const primary = textNodes[0];
    if (!primary) return "";
    let out = "";
    const walk = (node) => {
      if (node.nodeType === Node.TEXT_NODE) {
        out += node.textContent || "";
      } else if (node.nodeType === Node.ELEMENT_NODE) {
        const tag = node.tagName.toUpperCase();
        if (tag === "IMG" && node.getAttribute("alt")) {
          out += node.getAttribute("alt");
        } else if (tag === "BR") {
          out += "\n";
        } else {
          for (const child of node.childNodes) walk(child);
        }
      }
    };
    walk(primary);
    return out.trim();
  }

  function extractAuthor(article) {
    if (!article) return { author: "", handle: "" };
    const nameBlock = article.querySelector('[data-testid="User-Name"]');
    if (!nameBlock) return { author: "", handle: "" };
    const text = nameBlock.innerText || "";
    const lines = text
      .split("\n")
      .map((s) => s.trim())
      .filter(Boolean);
    const author = lines[0] || "";
    const handle = lines.find((l) => l.startsWith("@")) || "";
    return { author, handle };
  }

  function extractCanonicalUrl(article) {
    if (article) {
      // Best anchor: the permalink wrapping <time> inside the tweet header/footer
      const timeLinks = article.querySelectorAll('a[href*="/status/"]');
      for (const link of timeLinks) {
        if (link.querySelector("time")) {
          const cleaned = cleanStatusUrl(link.getAttribute("href"));
          if (cleaned) return cleaned;
        }
      }
      // Fallback: first /status/ anchor inside article
      for (const link of timeLinks) {
        const cleaned = cleanStatusUrl(link.getAttribute("href"));
        if (cleaned) return cleaned;
      }
    }
    return cleanStatusUrl(window.location.href);
  }

  function extractMedia(article) {
    const scope = article || document.querySelector('[aria-modal="true"]') || document;
    const images = [];
    const seen = new Set();

    const photoImgs = scope.querySelectorAll('[data-testid="tweetPhoto"] img, [data-testid="swipe-to-dismiss"] img');
    for (const img of photoImgs) {
      const upgraded = upgradeTwitterImageUrl(img.src || img.getAttribute("src") || "");
      if (upgraded && !seen.has(upgraded)) {
        seen.add(upgraded);
        images.push(upgraded);
      }
    }

    const videoEl = scope.querySelector('video');
    const hasVideo = Boolean(
      videoEl ||
      scope.querySelector('[data-testid="videoPlayer"], [data-testid="videoComponent"]')
    );

    let poster = "";
    if (videoEl && videoEl.poster) {
      poster = videoEl.poster;
    } else if (hasVideo) {
      const posterImg = scope.querySelector(
        '[data-testid="videoPlayer"] img, [data-testid="videoComponent"] img'
      );
      if (posterImg?.src) poster = posterImg.src;
    }

    return { images: images.slice(0, 8), poster, hasVideo };
  }

  function extractTweetPayload(bookmarkButton) {
    const article = bookmarkButton.closest('article[data-testid="tweet"]');
    const url = extractCanonicalUrl(article);
    if (!url) return null;

    const { author, handle } = extractAuthor(article);
    const text = extractTweetText(article);
    const { images, poster, hasVideo } = extractMedia(article);

    const displayTitle = text
      ? text.split("\n")[0].slice(0, 72)
      : [author, handle].filter(Boolean).join(" ") || url;

    return {
      url,
      source: "x_bookmark",
      title: displayTitle,
      author,
      handle,
      text,
      images,
      poster,
      hasVideo,
    };
  }

  // Sleek dark-glass micro toast on X page confirming sync with pit
  let toastEl = null;
  let toastTimer = null;

  function showPageToast(text, isError = false) {
    if (!toastEl) {
      toastEl = document.createElement("div");
      toastEl.id = "pit-x-sync-toast";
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

  function handleBookmarkClick(event) {
    const target = event.target;
    if (!(target instanceof Element)) return;

    // Only capture ADD bookmark (never removeBookmark)
    const bookmarkBtn =
      target.closest('[data-testid="bookmark"]') ||
      (target.closest('article[data-testid="tweet"]')
        ? target.closest('button[aria-label="书签"], button[aria-label="Bookmark"]')
        : null);
    if (!bookmarkBtn) return;
    if (bookmarkBtn.getAttribute("data-testid") === "removeBookmark") return;

    const payload = extractTweetPayload(bookmarkBtn);
    if (!payload) return;

    const now = Date.now();
    const prev = recentCaptures.get(payload.url) || 0;
    if (now - prev < 1500) return;
    recentCaptures.set(payload.url, now);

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

  // Capture phase ensures we read DOM before X swaps data-testid="bookmark" -> "removeBookmark"
  document.addEventListener("click", handleBookmarkClick, true);
})();
