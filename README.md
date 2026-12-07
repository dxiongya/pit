# pit — Native macOS Inspiration & Visual Vault

> Native macOS SwiftUI + Swift 6 rewrite of **pit** (`v0.3.0`).
> Looking for the previous Electron implementation? It is archived on the [`legacy/electron-v1`](https://github.com/dxiongya/pit/tree/legacy/electron-v1) branch.

## Highlights

- **Full-Bleed Masonry Wall**: Edge-to-edge Liquid Glass macOS interface (`macOS 15+`, Apple Silicon `arm64`), supporting images, videos, web links, X (Twitter) posts, Xiaohongshu notes, PDFs, Office/CSV documents, notes, and voice memos.
- **Fluid Cursor-Anchored Zoom**: 120fps continuous optical trackpad pinch zoom anchored at the mouse cursor with optical cross-dissolve column handoff, plus cursor-anchored Lightbox zoom.
- **Browse-First Gallery & Instant Video Playback**: Single-click directly opens Lightbox; long-press / marquee / `⌘+Click` enters multi-select; hover plays local and cached X/web videos inline with minimal cinema overlays and live progress/countdown indicators.
- **Desktop Quick-Stash Shelf (`⌥⇧P`) & Voice Memo (`⌥⇧R`)**: Collapsible draggable floating orb, global clipboard watcher, screen/window recorder, and original-audio + speech transcript voice capture.
- **Built-in Chrome Extension (`PITProjects/Resources/PitChromeExtension`)**: Localhost loopback bridge (`127.0.0.1:47891`) with independent toggles for X bookmark auto-capture and Xiaohongshu share-link auto-capture, plus automatic deduplication.
- **One-Click Share Links (`pit-share-worker`)**: Cloudflare Worker + R2 + KV service for instant expiring share links of individual items, folders, or projects.

## Repository Structure

```text
.
├── PITProjects/                 # Primary macOS app target ("PIT Projects" / local.pit.projects)
│   ├── Capture/                 # Clipboard, X/XHS readers, Chrome bridge, recorder, voice, share service
│   ├── Resources/PitChromeExtension/  # Bundled Manifest V3 Chrome extension
│   ├── Store/                   # ProjectStore & ProjectLibrary (GRDB/SQLite)
│   └── UI/                      # Masonry board, Lightbox, Liquid Glass sidebar & desktop shelf
├── pit/                         # Shared core models, GRDB store, paste pipeline, media & AI services
├── pit-share-worker/            # Cloudflare Worker share link backend (R2 + KV)
├── pit.xcodeproj/               # Xcode project
├── project.yml                  # XcodeGen specification
├── DESIGN.md                    # Visual & interaction design notes
└── SPEC.md                      # Functional specification
```

## Build from Source

Requires macOS 15+ and Xcode 16+ (Swift 6):

```bash
xcodebuild \
  -project pit.xcodeproj \
  -scheme PITProjects \
  -configuration Release \
  -destination 'platform=macOS' \
  ARCHS=arm64 \
  build
```

To regenerate the Xcode project from `project.yml` after adding/removing files:

```bash
xcodegen generate
```

## Share Worker Configuration

`pit-share-worker` expects `SHARE_UPLOAD_TOKEN` configured as a Wrangler secret (never commit `.share-token` or `.dev.vars`):

```bash
cd pit-share-worker
npx wrangler secret put SHARE_UPLOAD_TOKEN
npx wrangler deploy
```
