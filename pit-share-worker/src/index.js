/**
 * pit-share — Cloudflare Worker (R2 + KV)
 * Standard Workers ES Module, compatible with both Cloudflare Workers and xapi-workers.
 *
 * Endpoints:
 *   GET    /health
 *   POST   /api/upload?shareId=<id>&key=<filename>   (Bearer auth)
 *   POST   /api/shares                               (Bearer auth)
 *   GET    /api/shares/:id                           (Bearer auth)
 *   DELETE /api/shares/:id                           (Bearer auth)
 *   GET    /f/:shareId/:file                         (Public R2 media w/ Range)
 *   GET    /s/:id                                    (Public HTML Gallery)
 *   GET    /s/:id.json                               (Public sanitized manifest)
 */

const MAX_UPLOAD_BYTES = 95 * 1024 * 1024; // 95 MB per asset
const SHARE_ID_RE = /^[a-zA-Z0-9_-]{4,40}$/;
const FILE_KEY_RE = /^[a-zA-Z0-9._-]{1,120}$/;

export default {
  async fetch(request, env, ctx) {
    try {
      return await handleRequest(request, env, ctx);
    } catch (err) {
      console.error("Unhandled worker error:", err);
      return json({ ok: false, error: "Internal server error" }, 500);
    }
  },
};

async function handleRequest(request, env) {
  const url = new URL(request.url);
  const { pathname } = url;
  const method = request.method.toUpperCase();

  if (method === "OPTIONS") {
    return new Response(null, { status: 204, headers: corsHeaders() });
  }

  if (pathname === "/health" && method === "GET") {
    return json({
      ok: true,
      service: "pit-share",
      version: "1.0.0",
      bindings: {
        r2: Boolean(env.FILES),
        kv: Boolean(env.SHARES),
        authConfigured: Boolean(env.SHARE_UPLOAD_TOKEN),
      },
    });
  }

  if (pathname === "/" && method === "GET") {
    return htmlResponse(renderLandingHtml(), 200);
  }

  // Public file streaming from R2: /f/:shareId/:file
  if (pathname.startsWith("/f/") && (method === "GET" || method === "HEAD")) {
    const parts = pathname.slice(3).split("/");
    if (parts.length !== 2) return json({ ok: false, error: "Invalid file path" }, 400);
    const [shareId, rawFile] = parts;
    const fileKey = decodeURIComponent(rawFile);
    if (!SHARE_ID_RE.test(shareId) || !FILE_KEY_RE.test(fileKey)) {
      return json({ ok: false, error: "Invalid file identifier" }, 400);
    }
    return serveR2File(request, env, `shares/${shareId}/${fileKey}`, method === "HEAD");
  }

  // Public share JSON: /s/:id.json
  if (pathname.startsWith("/s/") && pathname.endsWith(".json") && method === "GET") {
    const shareId = pathname.slice(3, -5);
    if (!SHARE_ID_RE.test(shareId)) return json({ ok: false, error: "Invalid share id" }, 400);
    const manifest = await loadManifest(env, shareId);
    if (!manifest) return json({ ok: false, error: "Share not found or expired" }, 404);
    return json(manifest, 200, { "Cache-Control": "public, max-age=60" });
  }

  // Public share gallery HTML: /s/:id
  if (pathname.startsWith("/s/") && method === "GET") {
    const shareId = pathname.slice(3).replace(/\/$/, "");
    if (!SHARE_ID_RE.test(shareId)) {
      return htmlResponse(renderNotFoundHtml("链接格式无效"), 404);
    }
    const manifest = await loadManifest(env, shareId);
    if (!manifest) {
      return htmlResponse(renderNotFoundHtml("该分享链接已过期或已被撤销"), 404);
    }
    return htmlResponse(renderSharePageHtml(manifest, url.origin), 200, {
      "Cache-Control": "public, max-age=30",
    });
  }

  // Authenticated API endpoints
  if (pathname.startsWith("/api/")) {
    if (!isAuthorized(request, env)) {
      return json({ ok: false, error: "Unauthorized" }, 401);
    }

    if (pathname === "/api/upload" && method === "POST") {
      return handleUpload(request, env, url);
    }

    if (pathname === "/api/shares" && method === "POST") {
      return handleCreateShare(request, env, url);
    }

    if (pathname.startsWith("/api/shares/")) {
      const shareId = pathname.slice("/api/shares/".length).replace(/\/$/, "");
      if (!SHARE_ID_RE.test(shareId)) {
        return json({ ok: false, error: "Invalid share id" }, 400);
      }
      if (method === "GET") {
        const manifest = await loadManifest(env, shareId);
        if (!manifest) return json({ ok: false, error: "Not found" }, 404);
        return json({ ok: true, share: manifest });
      }
      if (method === "DELETE") {
        return handleDeleteShare(env, shareId);
      }
    }
  }

  return json({ ok: false, error: "Not found" }, 404);
}

// ---------------------------------------------------------------------------
// Auth & Utilities
// ---------------------------------------------------------------------------

function isAuthorized(request, env) {
  const expected = env.SHARE_UPLOAD_TOKEN;
  if (!expected || expected.length < 16) return false;
  const header = request.headers.get("Authorization") || "";
  if (!header.startsWith("Bearer ")) return false;
  const provided = header.slice(7).trim();
  return timingSafeEqual(provided, expected);
}

function timingSafeEqual(a, b) {
  const enc = new TextEncoder();
  const ab = enc.encode(a);
  const bb = enc.encode(b);
  if (ab.length !== bb.length) return false;
  let diff = 0;
  for (let i = 0; i < ab.length; i++) {
    diff |= ab[i] ^ bb[i];
  }
  return diff === 0;
}

function generateShareId(len = 10) {
  const alphabet = "abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789";
  const bytes = new Uint8Array(len);
  crypto.getRandomValues(bytes);
  let out = "";
  for (let i = 0; i < len; i++) {
    out += alphabet[bytes[i] % alphabet.length];
  }
  return out;
}

function corsHeaders() {
  return {
    "Access-Control-Allow-Origin": "*",
    "Access-Control-Allow-Methods": "GET, POST, DELETE, HEAD, OPTIONS",
    "Access-Control-Allow-Headers": "Authorization, Content-Type, X-Filename",
  };
}

function json(data, status = 200, extraHeaders = {}) {
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      ...corsHeaders(),
      ...extraHeaders,
    },
  });
}

function htmlResponse(html, status = 200, extraHeaders = {}) {
  return new Response(html, {
    status,
    headers: {
      "Content-Type": "text/html; charset=utf-8",
      "X-Content-Type-Options": "nosniff",
      "Referrer-Policy": "no-referrer-when-downgrade",
      ...extraHeaders,
    },
  });
}

// ---------------------------------------------------------------------------
// API Handlers
// ---------------------------------------------------------------------------

async function handleUpload(request, env, url) {
  const shareId = url.searchParams.get("shareId") || "";
  const rawKey = url.searchParams.get("key") || request.headers.get("X-Filename") || "";
  const fileKey = rawKey.replace(/[^a-zA-Z0-9._-]/g, "_").slice(0, 120);

  if (!SHARE_ID_RE.test(shareId)) {
    return json({ ok: false, error: "Invalid shareId" }, 400);
  }
  if (!fileKey || !FILE_KEY_RE.test(fileKey)) {
    return json({ ok: false, error: "Invalid file key" }, 400);
  }

  const contentLengthHeader = request.headers.get("Content-Length");
  if (contentLengthHeader) {
    const declared = Number(contentLengthHeader);
    if (!Number.isFinite(declared) || declared > MAX_UPLOAD_BYTES) {
      return json({ ok: false, error: "File exceeds 95 MB limit" }, 413);
    }
  }

  const contentType = request.headers.get("Content-Type") || guessMimeType(fileKey);
  const body = await request.arrayBuffer();
  if (body.byteLength === 0) {
    return json({ ok: false, error: "Empty upload body" }, 400);
  }
  if (body.byteLength > MAX_UPLOAD_BYTES) {
    return json({ ok: false, error: "File exceeds 95 MB limit" }, 413);
  }

  const r2Key = `shares/${shareId}/${fileKey}`;
  await env.FILES.put(r2Key, body, {
    httpMetadata: {
      contentType,
      cacheControl: "public, max-age=31536000, immutable",
    },
    customMetadata: {
      shareId,
      uploadedAt: new Date().toISOString(),
    },
  });

  const relativeUrl = `/f/${shareId}/${encodeURIComponent(fileKey)}`;
  return json({
    ok: true,
    shareId,
    key: fileKey,
    url: relativeUrl,
    absoluteUrl: `${url.origin}${relativeUrl}`,
    size: body.byteLength,
    contentType,
  });
}

async function handleCreateShare(request, env, url) {
  let payload;
  try {
    payload = await request.json();
  } catch {
    return json({ ok: false, error: "Invalid JSON body" }, 400);
  }

  if (!payload || !Array.isArray(payload.items) || payload.items.length === 0) {
    return json({ ok: false, error: "Share must include at least one item" }, 400);
  }
  if (payload.items.length > 200) {
    return json({ ok: false, error: "At most 200 items per share" }, 400);
  }

  let shareId = typeof payload.id === "string" && SHARE_ID_RE.test(payload.id)
    ? payload.id
    : generateShareId(10);

  const now = Date.now();
  const ttlSeconds = Number(payload.ttlSeconds || 0);
  const expiresAt = ttlSeconds > 0 ? new Date(now + ttlSeconds * 1000).toISOString() : null;

  const manifest = {
    version: 1,
    id: shareId,
    title: String(payload.title || "pit 灵感分享").slice(0, 140),
    subtitle: payload.subtitle ? String(payload.subtitle).slice(0, 240) : "",
    createdAt: new Date(now).toISOString(),
    expiresAt,
    ttlSeconds: ttlSeconds > 0 ? ttlSeconds : 0,
    items: payload.items.map(sanitizeItem),
  };

  const putOpts = {};
  if (ttlSeconds > 0) {
    putOpts.expirationTtl = Math.max(60, Math.min(ttlSeconds, 365 * 24 * 3600));
  }

  await env.SHARES.put(`share:${shareId}`, JSON.stringify(manifest), putOpts);

  return json({
    ok: true,
    id: shareId,
    url: `${url.origin}/s/${shareId}`,
    expiresAt,
    itemCount: manifest.items.length,
  });
}

async function handleDeleteShare(env, shareId) {
  await env.SHARES.delete(`share:${shareId}`);

  // Clean up all R2 objects under shares/<shareId>/
  let deletedObjects = 0;
  let cursor = undefined;
  const prefix = `shares/${shareId}/`;

  do {
    const listed = await env.FILES.list({ prefix, cursor, limit: 500 });
    if (listed.objects && listed.objects.length > 0) {
      const keys = listed.objects.map((o) => o.key);
      await env.FILES.delete(keys);
      deletedObjects += keys.length;
    }
    cursor = listed.truncated ? listed.cursor : undefined;
  } while (cursor);

  return json({ ok: true, id: shareId, deletedObjects });
}

async function loadManifest(env, shareId) {
  const raw = await env.SHARES.get(`share:${shareId}`);
  if (!raw) return null;
  try {
    const parsed = JSON.parse(raw);
    if (parsed.expiresAt && Date.parse(parsed.expiresAt) < Date.now()) {
      return null;
    }
    return parsed;
  } catch {
    return null;
  }
}

function sanitizeItem(item) {
  const allowedTypes = new Set(["image", "video", "audio", "text", "link", "document", "csv"]);
  const type = allowedTypes.has(item.type) ? item.type : "text";
  return {
    id: String(item.id || "").slice(0, 64),
    type,
    title: String(item.title || "").slice(0, 200),
    summary: String(item.summary || "").slice(0, 600),
    contentText: String(item.contentText || "").slice(0, 50000),
    sourceURL: typeof item.sourceURL === "string" && /^https?:\/\//i.test(item.sourceURL)
      ? item.sourceURL.slice(0, 2000)
      : "",
    platform: String(item.platform || "").slice(0, 40),
    mediaUrl: sanitizeLocalOrHttpUrl(item.mediaUrl),
    thumbUrl: sanitizeLocalOrHttpUrl(item.thumbUrl),
    fileName: String(item.fileName || "").slice(0, 180),
    mimeType: String(item.mimeType || "").slice(0, 120),
    fileSize: Number(item.fileSize || 0),
    width: Number(item.width || 0),
    height: Number(item.height || 0),
    duration: Number(item.duration || 0),
    tags: Array.isArray(item.tags)
      ? item.tags.map((t) => String(t).slice(0, 32)).filter(Boolean).slice(0, 12)
      : [],
    createdAt: String(item.createdAt || ""),
  };
}

function sanitizeLocalOrHttpUrl(u) {
  if (typeof u !== "string" || !u) return "";
  if (u.startsWith("/f/") || /^https?:\/\//i.test(u)) return u.slice(0, 2000);
  return "";
}

// ---------------------------------------------------------------------------
// R2 Streaming with HTTP Range Support (Safari/iOS video & audio scrubbing)
// ---------------------------------------------------------------------------

async function serveR2File(request, env, r2Key, headOnly) {
  const rangeHeader = request.headers.get("Range");

  if (headOnly) {
    const head = await env.FILES.head(r2Key);
    if (!head) return new Response("Not Found", { status: 404 });
    const headers = buildObjectHeaders(head, r2Key);
    headers.set("Content-Length", String(head.size));
    return new Response(null, { status: 200, headers });
  }

  let range = undefined;
  if (rangeHeader && rangeHeader.startsWith("bytes=")) {
    const match = /^bytes=(\d*)-(\d*)$/.exec(rangeHeader.trim());
    if (match) {
      const startStr = match[1];
      const endStr = match[2];
      if (startStr !== "" && endStr !== "") {
        const start = Number(startStr);
        const end = Number(endStr);
        if (end >= start) {
          range = { offset: start, length: end - start + 1 };
        }
      } else if (startStr !== "") {
        range = { offset: Number(startStr) };
      } else if (endStr !== "") {
        range = { suffix: Number(endStr) };
      }
    }
  }

  const obj = await env.FILES.get(r2Key, range ? { range } : undefined);
  if (!obj) return new Response("Not Found", { status: 404 });

  const headers = buildObjectHeaders(obj, r2Key);

  if (range && obj.range) {
    const offset = obj.range.offset ?? 0;
    const length = obj.range.length ?? (obj.size - offset);
    const end = offset + length - 1;
    headers.set("Content-Range", `bytes ${offset}-${end}/${obj.size}`);
    headers.set("Content-Length", String(length));
    return new Response(obj.body, { status: 206, headers });
  }

  headers.set("Content-Length", String(obj.size));
  return new Response(obj.body, { status: 200, headers });
}

function buildObjectHeaders(obj, r2Key) {
  const headers = new Headers();
  obj.writeHttpMetadata(headers);
  if (!headers.get("Content-Type")) {
    headers.set("Content-Type", guessMimeType(r2Key));
  }
  headers.set("Accept-Ranges", "bytes");
  headers.set("Cache-Control", "public, max-age=31536000, immutable");
  if (obj.httpEtag) headers.set("ETag", obj.httpEtag);
  for (const [k, v] of Object.entries(corsHeaders())) {
    headers.set(k, v);
  }
  return headers;
}

function guessMimeType(name) {
  const ext = (name.split(".").pop() || "").toLowerCase();
  const map = {
    jpg: "image/jpeg",
    jpeg: "image/jpeg",
    png: "image/png",
    webp: "image/webp",
    gif: "image/gif",
    heic: "image/heic",
    svg: "image/svg+xml",
    mp4: "video/mp4",
    mov: "video/quicktime",
    webm: "video/webm",
    m4a: "audio/mp4",
    mp3: "audio/mpeg",
    wav: "audio/wav",
    ogg: "audio/ogg",
    pdf: "application/pdf",
    csv: "text/csv; charset=utf-8",
    txt: "text/plain; charset=utf-8",
    md: "text/markdown; charset=utf-8",
    json: "application/json; charset=utf-8",
    zip: "application/zip",
  };
  return map[ext] || "application/octet-stream";
}

// ---------------------------------------------------------------------------
// HTML Rendering (pit Dark Glass Aesthetic + Lightbox + OG Tags)
// ---------------------------------------------------------------------------

function escapeHtml(str) {
  return String(str ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

function formatBytes(bytes) {
  if (!bytes || bytes <= 0) return "";
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

function formatDuration(sec) {
  if (!sec || sec <= 0) return "";
  const total = Math.round(sec);
  const m = Math.floor(total / 60);
  const s = total % 60;
  return `${m}:${String(s).padStart(2, "0")}`;
}

function formatExpiryLabel(expiresAt) {
  if (!expiresAt) return "长期有效";
  const diffMs = Date.parse(expiresAt) - Date.now();
  if (diffMs <= 0) return "即将过期";
  const days = Math.ceil(diffMs / (24 * 3600 * 1000));
  if (days <= 1) {
    const hours = Math.max(1, Math.ceil(diffMs / (3600 * 1000)));
    return `${hours} 小时后过期`;
  }
  return `${days} 天后过期`;
}

function renderLandingHtml() {
  return `<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width,initial-scale=1" />
  <title>pit Share</title>
  <style>
    body{margin:0;min-height:100vh;display:grid;place-items:center;background:#0d0f12;color:#eef2f7;font-family:-apple-system,BlinkMacSystemFont,"SF Pro Text","PingFang SC",sans-serif}
    .box{padding:28px 34px;border-radius:20px;background:rgba(255,255,255,.04);border:1px solid rgba(255,255,255,.08);text-align:center;max-width:420px}
    h1{margin:0 0 8px;font-size:20px;font-weight:600;letter-spacing:-.02em}
    p{margin:0;font-size:13px;color:rgba(238,242,247,.58);line-height:1.6}
  </style>
</head>
<body>
  <div class="box">
    <h1>pit Share</h1>
    <p>通过 pit 一键生成的私有只读分享页面。<br/>访问具体分享链接 <code>/s/&lt;id&gt;</code> 以查看内容。</p>
  </div>
</body>
</html>`;
}

function renderNotFoundHtml(message) {
  return `<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width,initial-scale=1" />
  <title>链接不可用 · pit Share</title>
  <style>
    body{margin:0;min-height:100vh;display:grid;place-items:center;background:#0d0f12;color:#eef2f7;font-family:-apple-system,BlinkMacSystemFont,"SF Pro Text","PingFang SC",sans-serif}
    .box{padding:32px 36px;border-radius:22px;background:rgba(255,255,255,.04);border:1px solid rgba(255,255,255,.09);text-align:center;max-width:400px}
    .dot{width:44px;height:44px;margin:0 auto 14px;border-radius:14px;background:rgba(255,255,255,.06);display:grid;place-items:center;font-size:20px}
    h1{margin:0 0 8px;font-size:18px;font-weight:600}
    p{margin:0;font-size:13px;color:rgba(238,242,247,.58);line-height:1.6}
  </style>
</head>
<body>
  <div class="box">
    <div class="dot">✦</div>
    <h1>无法打开此分享</h1>
    <p>${escapeHtml(message)}</p>
  </div>
</body>
</html>`;
}

function renderSharePageHtml(manifest, origin) {
  const items = manifest.items || [];
  const isSingle = items.length === 1;
  const pageTitle = manifest.title || "pit 灵感分享";
  const countText = `${items.length} 项素材`;
  const expiryText = formatExpiryLabel(manifest.expiresAt);
  const shareUrl = `${origin}/s/${manifest.id}`;

  const firstPreview = items.find((i) => i.thumbUrl || (i.type === "image" && i.mediaUrl));
  const ogImageRel = firstPreview ? (firstPreview.thumbUrl || firstPreview.mediaUrl) : "";
  const ogImage = ogImageRel
    ? (ogImageRel.startsWith("http") ? ogImageRel : `${origin}${ogImageRel}`)
    : "";
  const ogDesc = manifest.subtitle
    || items[0]?.summary
    || `${countText} · 来自 pit 的灵感分享`;

  const safeDataJson = JSON.stringify(items).replace(/</g, "\\u003c");
  const cardsHtml = items.map((item, idx) => renderCard(item, idx, isSingle)).join("\n");

  return `<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover" />
  <title>${escapeHtml(pageTitle)} · pit</title>
  <meta name="description" content="${escapeHtml(ogDesc)}" />
  <meta property="og:type" content="website" />
  <meta property="og:title" content="${escapeHtml(pageTitle)}" />
  <meta property="og:description" content="${escapeHtml(ogDesc)}" />
  <meta property="og:url" content="${escapeHtml(shareUrl)}" />
  ${ogImage ? `<meta property="og:image" content="${escapeHtml(ogImage)}" />` : ""}
  <meta name="twitter:card" content="${ogImage ? "summary_large_image" : "summary"}" />
  <style>
    :root {
      --bg: #0c0e12;
      --surface: rgba(255,255,255,0.045);
      --surface-hover: rgba(255,255,255,0.07);
      --border: rgba(255,255,255,0.085);
      --text: #f3f5f8;
      --text-2: rgba(243,245,248,0.68);
      --text-3: rgba(243,245,248,0.44);
      --accent: #3b82f6;
      --pill: rgba(255,255,255,0.075);
      --radius: 16px;
    }
    * { box-sizing: border-box; }
    html, body { margin: 0; padding: 0; background: var(--bg); color: var(--text); font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", "Helvetica Neue", sans-serif; -webkit-font-smoothing: antialiased; }
    a { color: inherit; text-decoration: none; }

    .topbar {
      position: sticky; top: 0; z-index: 40;
      backdrop-filter: blur(22px) saturate(160%);
      -webkit-backdrop-filter: blur(22px) saturate(160%);
      background: rgba(12,14,18,0.78);
      border-bottom: 1px solid var(--border);
    }
    .topbar-inner {
      max-width: 1320px; margin: 0 auto; padding: 14px 20px;
      display: flex; align-items: center; justify-content: space-between; gap: 14px;
    }
    .brand { display: flex; align-items: center; gap: 11px; min-width: 0; }
    .logo {
      width: 30px; height: 30px; border-radius: 9px; flex: none;
      background: linear-gradient(145deg, #272c36, #161920);
      border: 1px solid rgba(255,255,255,0.12);
      display: grid; place-items: center; font-weight: 700; font-size: 13px; letter-spacing: -0.04em;
    }
    .title-wrap { min-width: 0; }
    .title { font-size: 15px; font-weight: 600; letter-spacing: -0.015em; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
    .meta { font-size: 12px; color: var(--text-3); margin-top: 2px; display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
    .actions { display: flex; align-items: center; gap: 8px; flex: none; }
    .btn {
      appearance: none; border: 1px solid var(--border); background: var(--pill); color: var(--text);
      font-size: 12px; font-weight: 500; padding: 7px 13px; border-radius: 999px; cursor: pointer;
      transition: background .15s, border-color .15s, transform .12s;
      display: inline-flex; align-items: center; gap: 6px;
    }
    .btn:hover { background: rgba(255,255,255,0.12); border-color: rgba(255,255,255,0.18); }
    .btn:active { transform: scale(0.97); }
    .btn-primary { background: var(--accent); border-color: transparent; color: #fff; }
    .btn-primary:hover { background: #2563eb; }

    .container { max-width: 1320px; margin: 0 auto; padding: 24px 20px 64px; }

    /* Single-item hero showcase */
    .single-wrap { max-width: 860px; margin: 12px auto 0; }

    /* Multi-item responsive masonry */
    .masonry {
      column-count: 4; column-gap: 14px;
    }
    @media (max-width: 1120px) { .masonry { column-count: 3; } }
    @media (max-width: 780px) { .masonry { column-count: 2; column-gap: 10px; } }
    @media (max-width: 480px) { .masonry { column-count: 1; } }

    .card {
      break-inside: avoid; margin-bottom: 14px;
      border-radius: var(--radius); overflow: hidden;
      background: var(--surface); border: 1px solid var(--border);
      transition: border-color .18s, transform .18s, background .18s;
      display: flex; flex-direction: column;
    }
    .card:hover { border-color: rgba(255,255,255,0.16); background: var(--surface-hover); }

    .media-box { position: relative; background: #14171d; overflow: hidden; cursor: zoom-in; }
    .media-box img { width: 100%; height: auto; display: block; object-fit: cover; }
    .single-wrap .media-box img { max-height: 76vh; object-fit: contain; background: #0a0c10; }
    .media-box video { width: 100%; display: block; max-height: 76vh; background: #000; }

    .badge {
      position: absolute; top: 10px; right: 10px;
      padding: 3px 8px; border-radius: 999px; font-size: 11px; font-weight: 600;
      background: rgba(12,14,18,0.72); border: 1px solid rgba(255,255,255,0.12);
      backdrop-filter: blur(10px); color: #fff;
    }

    .card-body { padding: 13px 15px 14px; display: flex; flex-direction: column; gap: 8px; }
    .card-title { font-size: 14px; font-weight: 600; line-height: 1.42; color: var(--text); word-break: break-word; }
    .card-summary { font-size: 12.5px; line-height: 1.58; color: var(--text-2); word-break: break-word; }
    .card-text {
      font-size: 13.5px; line-height: 1.68; color: rgba(243,245,248,0.9);
      white-space: pre-wrap; word-break: break-word;
    }
    .single-wrap .card-text { font-size: 14.5px; }

    .audio-shell {
      padding: 16px; background: linear-gradient(135deg, rgba(59,130,246,0.14), rgba(168,85,247,0.08));
      border-bottom: 1px solid var(--border); display: flex; flex-direction: column; gap: 10px;
    }
    .audio-head { display: flex; align-items: center; justify-content: space-between; gap: 10px; font-size: 12px; color: var(--text-2); }
    audio { width: 100%; height: 36px; border-radius: 999px; }

    .doc-shell {
      padding: 18px 16px; display: flex; align-items: center; justify-content: space-between; gap: 12px;
      background: rgba(255,255,255,0.03); border-bottom: 1px solid var(--border);
    }
    .doc-icon {
      width: 40px; height: 40px; border-radius: 11px; flex: none;
      background: rgba(59,130,246,0.15); border: 1px solid rgba(59,130,246,0.28);
      display: grid; place-items: center; font-size: 17px;
    }
    .doc-meta { min-width: 0; flex: 1; }
    .doc-name { font-size: 13.5px; font-weight: 600; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
    .doc-sub { font-size: 11.5px; color: var(--text-3); margin-top: 2px; }

    .tags { display: flex; flex-wrap: wrap; gap: 6px; margin-top: 2px; }
    .tag {
      font-size: 11px; color: var(--text-2); padding: 2px 8px; border-radius: 999px;
      background: rgba(255,255,255,0.06); border: 1px solid rgba(255,255,255,0.06);
    }
    .card-foot {
      display: flex; align-items: center; justify-content: space-between; gap: 8px;
      padding-top: 4px; font-size: 11.5px; color: var(--text-3);
    }
    .link-out {
      display: inline-flex; align-items: center; gap: 4px; color: #7cb3ff; font-size: 12px; font-weight: 500;
    }
    .link-out:hover { text-decoration: underline; }

    .ocr-box {
      margin-top: 4px; padding: 10px 12px; border-radius: 10px;
      background: rgba(255,255,255,0.035); border: 1px solid rgba(255,255,255,0.06);
      font-size: 12px; line-height: 1.6; color: var(--text-2); white-space: pre-wrap; word-break: break-word;
    }
    .ocr-label { font-size: 11px; color: var(--text-3); margin-bottom: 4px; font-weight: 600; letter-spacing: 0.02em; }

    /* Lightbox */
    .lb {
      position: fixed; inset: 0; z-index: 100; background: rgba(7,9,12,0.92);
      backdrop-filter: blur(18px); display: none; flex-direction: column;
    }
    .lb.open { display: flex; }
    .lb-top {
      padding: 14px 20px; display: flex; align-items: center; justify-content: space-between;
      border-bottom: 1px solid var(--border); gap: 12px;
    }
    .lb-title { font-size: 14px; font-weight: 600; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
    .lb-main {
      flex: 1; min-height: 0; display: flex; align-items: center; justify-content: center;
      padding: 20px; position: relative; gap: 20px;
    }
    .lb-stage { max-width: 100%; max-height: 100%; display: flex; align-items: center; justify-content: center; flex: 1; min-width: 0; }
    .lb-stage img, .lb-stage video { max-width: 100%; max-height: calc(100vh - 130px); border-radius: 12px; box-shadow: 0 20px 60px rgba(0,0,0,0.55); }
    .lb-side {
      width: 320px; max-height: calc(100vh - 130px); overflow-y: auto; flex: none;
      padding: 16px; border-radius: 14px; background: rgba(255,255,255,0.045); border: 1px solid var(--border);
      display: flex; flex-direction: column; gap: 12px;
    }
    @media (max-width: 900px) { .lb-main { flex-direction: column; overflow-y: auto; } .lb-side { width: 100%; max-height: none; } }
    .lb-nav {
      position: fixed; top: 50%; transform: translateY(-50%); z-index: 105;
      width: 40px; height: 40px; border-radius: 999px; border: 1px solid rgba(255,255,255,0.16);
      background: rgba(16,19,25,0.75); color: #fff; font-size: 18px; cursor: pointer;
    }
    .lb-prev { left: 16px; }
    .lb-next { right: 16px; }

    .toast {
      position: fixed; bottom: 24px; left: 50%; transform: translateX(-50%) translateY(16px);
      background: rgba(24,28,36,0.95); border: 1px solid rgba(255,255,255,0.14); color: #fff;
      padding: 9px 16px; border-radius: 999px; font-size: 12.5px; opacity: 0; pointer-events: none;
      transition: opacity .2s, transform .2s; z-index: 200;
    }
    .toast.show { opacity: 1; transform: translateX(-50%) translateY(0); }

    footer { text-align: center; font-size: 11.5px; color: var(--text-3); padding: 12px 20px 36px; }
  </style>
</head>
<body>
  <header class="topbar">
    <div class="topbar-inner">
      <div class="brand">
        <div class="logo">pit</div>
        <div class="title-wrap">
          <div class="title">${escapeHtml(pageTitle)}</div>
          <div class="meta">
            <span>${escapeHtml(countText)}</span>
            <span>·</span>
            <span>${escapeHtml(expiryText)}</span>
          </div>
        </div>
      </div>
      <div class="actions">
        <button class="btn" id="copyLinkBtn" type="button">复制链接</button>
      </div>
    </div>
  </header>

  <main class="container">
    <div class="${isSingle ? "single-wrap" : "masonry"}">
      ${cardsHtml}
    </div>
  </main>

  <footer>Shared with pit · 只读灵感分享</footer>

  <div class="lb" id="lightbox" aria-hidden="true">
    <div class="lb-top">
      <div class="lb-title" id="lbTitle"></div>
      <div class="actions">
        <a class="btn" id="lbDownload" download style="display:none">下载原文件</a>
        <button class="btn" id="lbCopyText" type="button" style="display:none">复制文字</button>
        <button class="btn" id="lbClose" type="button">关闭 (Esc)</button>
      </div>
    </div>
    <div class="lb-main">
      <div class="lb-stage" id="lbStage"></div>
      <aside class="lb-side" id="lbSide" style="display:none"></aside>
    </div>
    <button class="lb-nav lb-prev" id="lbPrev" type="button" aria-label="上一项">‹</button>
    <button class="lb-nav lb-next" id="lbNext" type="button" aria-label="下一项">›</button>
  </div>

  <div class="toast" id="toast"></div>

  <script>
    const ITEMS = ${safeDataJson};
    const toastEl = document.getElementById("toast");
    let toastTimer = null;
    function showToast(msg) {
      toastEl.textContent = msg;
      toastEl.classList.add("show");
      clearTimeout(toastTimer);
      toastTimer = setTimeout(() => toastEl.classList.remove("show"), 2000);
    }

    document.getElementById("copyLinkBtn").addEventListener("click", async () => {
      try {
        await navigator.clipboard.writeText(window.location.href);
        showToast("已复制分享链接");
      } catch {
        showToast("请手动复制地址栏链接");
      }
    });

    const lb = document.getElementById("lightbox");
    const lbTitle = document.getElementById("lbTitle");
    const lbStage = document.getElementById("lbStage");
    const lbSide = document.getElementById("lbSide");
    const lbDownload = document.getElementById("lbDownload");
    const lbCopyText = document.getElementById("lbCopyText");
    const lbPrev = document.getElementById("lbPrev");
    const lbNext = document.getElementById("lbNext");
    let activeIndex = -1;

    function openLightbox(idx) {
      const item = ITEMS[idx];
      if (!item) return;
      activeIndex = idx;
      lbTitle.textContent = item.title || item.fileName || "素材预览";
      lbStage.innerHTML = "";
      if (item.type === "image" && item.mediaUrl) {
        const img = document.createElement("img");
        img.src = item.mediaUrl;
        img.alt = item.title || "";
        lbStage.appendChild(img);
      } else if (item.type === "video" && item.mediaUrl) {
        const vid = document.createElement("video");
        vid.src = item.mediaUrl;
        vid.controls = true;
        vid.playsInline = true;
        vid.autoplay = true;
        lbStage.appendChild(vid);
      } else if (item.thumbUrl) {
        const img = document.createElement("img");
        img.src = item.thumbUrl;
        lbStage.appendChild(img);
      }

      if (item.mediaUrl) {
        lbDownload.href = item.mediaUrl;
        lbDownload.style.display = "inline-flex";
      } else {
        lbDownload.style.display = "none";
      }

      const copySource = item.contentText || item.summary || item.sourceURL || "";
      if (copySource) {
        lbCopyText.style.display = "inline-flex";
        lbCopyText.onclick = async () => {
          try { await navigator.clipboard.writeText(copySource); showToast("已复制文本内容"); } catch {}
        };
      } else {
        lbCopyText.style.display = "none";
      }

      const sideParts = [];
      if (item.summary) {
        sideParts.push('<div><div class="ocr-label">智能总结</div><div class="card-summary">' + esc(item.summary) + '</div></div>');
      }
      if (item.tags && item.tags.length) {
        sideParts.push('<div class="tags">' + item.tags.map(t => '<span class="tag">#' + esc(t) + '</span>').join("") + '</div>');
      }
      if (item.contentText) {
        sideParts.push('<div><div class="ocr-label">识别文字 / 内容</div><div class="ocr-box">' + esc(item.contentText) + '</div></div>');
      }
      if (item.sourceURL) {
        sideParts.push('<a class="link-out" href="' + esc(item.sourceURL) + '" target="_blank" rel="noopener noreferrer">打开原链接 ↗</a>');
      }

      if (sideParts.length) {
        lbSide.innerHTML = sideParts.join("");
        lbSide.style.display = "flex";
      } else {
        lbSide.style.display = "none";
      }

      lbPrev.style.display = ITEMS.length > 1 ? "block" : "none";
      lbNext.style.display = ITEMS.length > 1 ? "block" : "none";
      lb.classList.add("open");
      lb.setAttribute("aria-hidden", "false");
    }

    function closeLightbox() {
      lb.classList.remove("open");
      lb.setAttribute("aria-hidden", "true");
      lbStage.innerHTML = "";
      activeIndex = -1;
    }

    function esc(s) {
      return String(s).replace(/&/g,"&amp;").replace(/</g,"&lt;").replace(/>/g,"&gt;").replace(/"/g,"&quot;");
    }

    document.querySelectorAll("[data-open-idx]").forEach(el => {
      el.addEventListener("click", () => openLightbox(Number(el.dataset.openIdx)));
    });
    document.querySelectorAll("[data-copy-idx]").forEach(el => {
      el.addEventListener("click", async (e) => {
        e.stopPropagation();
        const item = ITEMS[Number(el.dataset.copyIdx)];
        if (!item) return;
        const txt = item.contentText || item.summary || item.sourceURL || item.title || "";
        try { await navigator.clipboard.writeText(txt); showToast("已复制文字"); } catch {}
      });
    });

    document.getElementById("lbClose").addEventListener("click", closeLightbox);
    lb.addEventListener("click", (e) => { if (e.target === lb) closeLightbox(); });
    lbPrev.addEventListener("click", () => openLightbox((activeIndex - 1 + ITEMS.length) % ITEMS.length));
    lbNext.addEventListener("click", () => openLightbox((activeIndex + 1) % ITEMS.length));
    document.addEventListener("keydown", (e) => {
      if (activeIndex < 0) return;
      if (e.key === "Escape") closeLightbox();
      if (e.key === "ArrowLeft" && ITEMS.length > 1) openLightbox((activeIndex - 1 + ITEMS.length) % ITEMS.length);
      if (e.key === "ArrowRight" && ITEMS.length > 1) openLightbox((activeIndex + 1) % ITEMS.length);
    });
  </script>
</body>
</html>`;
}

function renderCard(item, idx, isSingle) {
  const tagsHtml = item.tags && item.tags.length
    ? `<div class="tags">${item.tags.map((t) => `<span class="tag">#${escapeHtml(t)}</span>`).join("")}</div>`
    : "";

  if (item.type === "image") {
    const imgSrc = item.mediaUrl || item.thumbUrl;
    const hasMeta = item.title || item.summary || (item.tags && item.tags.length) || (isSingle && item.contentText);
    return `<article class="card">
      ${imgSrc ? `<div class="media-box" data-open-idx="${idx}">
        <img src="${escapeHtml(imgSrc)}" alt="${escapeHtml(item.title || "图片")}" loading="${idx < 6 ? "eager" : "lazy"}" />
      </div>` : ""}
      ${hasMeta ? `<div class="card-body">
        ${item.title ? `<div class="card-title">${escapeHtml(item.title)}</div>` : ""}
        ${item.summary ? `<div class="card-summary">${escapeHtml(item.summary)}</div>` : ""}
        ${isSingle && item.contentText ? `<div class="ocr-box"><div class="ocr-label">识别文字</div>${escapeHtml(item.contentText)}</div>` : ""}
        ${tagsHtml}
      </div>` : ""}
    </article>`;
  }

  if (item.type === "video") {
    const dur = formatDuration(item.duration);
    return `<article class="card">
      <div class="media-box" style="cursor:default">
        ${item.mediaUrl ? `<video src="${escapeHtml(item.mediaUrl)}" ${item.thumbUrl ? `poster="${escapeHtml(item.thumbUrl)}"` : ""} controls playsinline preload="metadata"></video>` : ""}
        ${dur ? `<span class="badge">${escapeHtml(dur)}</span>` : ""}
      </div>
      <div class="card-body">
        ${item.title ? `<div class="card-title">${escapeHtml(item.title)}</div>` : ""}
        ${item.summary ? `<div class="card-summary">${escapeHtml(item.summary)}</div>` : ""}
        ${tagsHtml}
        <div class="card-foot">
          <span>${escapeHtml(formatBytes(item.fileSize) || "视频")}</span>
          ${item.mediaUrl ? `<a class="link-out" href="${escapeHtml(item.mediaUrl)}" download>下载视频</a>` : ""}
        </div>
      </div>
    </article>`;
  }

  if (item.type === "audio") {
    const dur = formatDuration(item.duration);
    return `<article class="card">
      <div class="audio-shell">
        <div class="audio-head">
          <span>🎙 语音灵感${dur ? ` · ${escapeHtml(dur)}` : ""}</span>
          ${item.mediaUrl ? `<a class="link-out" href="${escapeHtml(item.mediaUrl)}" download>下载音频</a>` : ""}
        </div>
        ${item.mediaUrl ? `<audio src="${escapeHtml(item.mediaUrl)}" controls preload="metadata"></audio>` : ""}
      </div>
      <div class="card-body">
        ${item.title ? `<div class="card-title">${escapeHtml(item.title)}</div>` : ""}
        ${item.contentText ? `<div class="card-text">${escapeHtml(item.contentText)}</div>` : (item.summary ? `<div class="card-summary">${escapeHtml(item.summary)}</div>` : "")}
        ${tagsHtml}
        ${item.contentText ? `<div class="card-foot"><span>语音转写</span><button class="btn" type="button" data-copy-idx="${idx}">复制文字</button></div>` : ""}
      </div>
    </article>`;
  }

  if (item.type === "link") {
    const cover = item.thumbUrl || item.mediaUrl;
    const host = safeHost(item.sourceURL);
    return `<article class="card">
      ${cover ? `<div class="media-box" data-open-idx="${idx}">
        <img src="${escapeHtml(cover)}" alt="${escapeHtml(item.title || host)}" loading="lazy" />
        ${item.platform ? `<span class="badge">${escapeHtml(item.platform)}</span>` : ""}
      </div>` : ""}
      <div class="card-body">
        ${item.title ? `<div class="card-title">${escapeHtml(item.title)}</div>` : ""}
        ${item.summary ? `<div class="card-summary">${escapeHtml(item.summary)}</div>` : ""}
        ${tagsHtml}
        <div class="card-foot">
          <span>${escapeHtml(host || item.platform || "网页链接")}</span>
          ${item.sourceURL ? `<a class="link-out" href="${escapeHtml(item.sourceURL)}" target="_blank" rel="noopener noreferrer">打开链接 ↗</a>` : ""}
        </div>
      </div>
    </article>`;
  }

  if (item.type === "document" || item.type === "csv") {
    const label = item.fileName || item.title || "附件文件";
    return `<article class="card">
      <div class="doc-shell">
        <div class="doc-icon">${item.type === "csv" ? "📊" : "📄"}</div>
        <div class="doc-meta">
          <div class="doc-name">${escapeHtml(label)}</div>
          <div class="doc-sub">${escapeHtml(formatBytes(item.fileSize) || item.mimeType || "文档")}</div>
        </div>
        ${item.mediaUrl ? `<a class="btn btn-primary" href="${escapeHtml(item.mediaUrl)}" download="${escapeHtml(label)}">下载</a>` : ""}
      </div>
      ${(item.summary || item.contentText || tagsHtml) ? `<div class="card-body">
        ${item.summary ? `<div class="card-summary">${escapeHtml(item.summary)}</div>` : ""}
        ${item.contentText ? `<div class="ocr-box">${escapeHtml(item.contentText.slice(0, isSingle ? 6000 : 800))}</div>` : ""}
        ${tagsHtml}
      </div>` : ""}
    </article>`;
  }

  // Default: text / note
  return `<article class="card">
    <div class="card-body">
      ${item.title ? `<div class="card-title">${escapeHtml(item.title)}</div>` : ""}
      ${item.contentText ? `<div class="card-text">${escapeHtml(item.contentText)}</div>` : (item.summary ? `<div class="card-summary">${escapeHtml(item.summary)}</div>` : "")}
      ${tagsHtml}
      <div class="card-foot">
        <span>文本笔记</span>
        <button class="btn" type="button" data-copy-idx="${idx}">复制文字</button>
      </div>
    </div>
  </article>`;
}

function safeHost(u) {
  if (!u) return "";
  try {
    return new URL(u).hostname.replace(/^www\./, "");
  } catch {
    return "";
  }
}
