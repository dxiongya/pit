# pit — 产品规格（第一部分：粘贴 / 存储 / 自动归类）

## 定位
macOS 原生应用（SwiftUI + AppKit）。用户按 ⌘V 粘贴任何内容，app 自动识别类型、存储、生成标题/摘要/标签，并归入用户自定义的集合（Collection）。AI 能力完全由用户自配 provider，未配置时纯规则降级可用。

## 分类模型（三层）
1. **类型 Type**（固有，规则识别）：`image` / `video` / `link` / `text`
2. **集合 Collection**（用户建，AI 路由投递）：每个集合 **严格单类型**（`allowed_type`），有 `name + description + color`。`description` 是给 AI 的路由提示。预置集合：Inbox（特殊兜底，全类型）、Links、Images、Notes、Videos。
3. **标签 Tags**（AI 提取，扁平可多挂，2–4 个/条）：用户可编辑，用户改过的标 `source=user`，AI 重跑不覆盖。

置信度不足 → 进 Inbox。用户手动移动条目是后续优化归类的反馈数据（第一阶段只记录，不学习）。

## 数据模型（GRDB + SQLite）
```sql
collections:  id TEXT PK, name TEXT, description TEXT, allowed_type TEXT,  -- image|video|link|text|any(仅Inbox)
              color TEXT, sort INTEGER, is_inbox INTEGER DEFAULT 0, created_at REAL
items:        id TEXT PK, type TEXT,            -- image|video|link|text
              content_text TEXT,                -- text 正文 / link 的 URL / 图片描述前为空
              file_path TEXT,                   -- image/video 本地文件
              thumb_path TEXT,                  -- 缩略图
              source_url TEXT,                  -- 来源（图片从网页拷出时的页面URL，可空）
              title TEXT, summary TEXT,
              collection_id TEXT REFERENCES collections(id),
              status TEXT,                      -- pending|enriching|done|failed
              created_at REAL, updated_at REAL
tags:         id TEXT PK, name TEXT UNIQUE, color TEXT
item_tags:    item_id, tag_id, source TEXT      -- ai|user ；PK(item_id, tag_id)
providers:    id TEXT PK, name TEXT, kind TEXT, -- anthropic|openai|gemini|openai_compat
              base_url TEXT,                    -- openai_compat 必填
              keychain_key TEXT,                -- Keychain item 标识，key 本体在 Keychain
              created_at REAL
provider_models: id TEXT PK, provider_id REFERENCES providers(id),
              model TEXT, is_default INTEGER, cap_img INTEGER, cap_vid INTEGER, cap_aud INTEGER
feature_routes:  feature TEXT PK,               -- understand|classify （后续 embedding 等）
              provider_id, model
items_fts:    FTS5(title, summary, content_text, tags)  -- 外部内容表关联 items
```
文件存 `~/Library/Application Support/pit/files/`，缩略图 `.../thumbs/`，DB 在 `.../pit.sqlite`。

## 粘贴处理管线
```
⌘V（窗口内监听 NSEvent + NSPasteboard）
 → 类型识别（同步规则）：
     剪贴板含图片数据 → image；含文件URL且为视频/图片扩展名 → video/image
     文本是合法 http(s) URL（单行、无空格）→ link；其余文本 → text
 → 立即落库 status=pending，卡片出现在网格顶部
 → 异步处理（任一失败只降级不丢数据）：
     image: 写文件 + 生成缩略图（最长边 512）
     link:  抓 HTML（10s 超时），解析 og:title/og:description/og:image；失败用域名当标题
     video: 第一阶段只存文件 + AVFoundation 抽首帧做缩略图，不做内容理解
     text:  直接就绪；超过一定长度截取摘要
 → AI 增强（配了 provider 才跑，status=enriching→done）：
     understand 功能位：生成 title(≤12词) / summary(≤2句) / tags(2–4个)
       图片走带 IMG 能力标的模型（base64 图）；无视觉模型则跳过图片描述
     classify 功能位：在同 allowed_type 的集合中选一个（返回集合id或 null→Inbox）
       候选集合为空（该类型无用户集合）→ Inbox
```

## AI 配置（Settings 窗口）
- Provider 列表：name / kind 徽标 / 默认 model；操作：⚡测试、编辑、删除
- 编辑 provider：kind 选择（Anthropic / OpenAI / Gemini / OpenAI Compatible）、name、API key（Keychain）、base URL（kind=openai_compat 时显示）、models 列表（每个可设 IMG/VID/AUD 能力标、设为默认、⚡测试、删除）
- Feature routing：`理解 · understand`（说明：需要视觉模型处理图片）、`路由 · auto-classify`，各自绑定 provider+model 下拉
- 未配置：AI 步骤整体跳过，UI 设置入口有引导提示

## UI（深色，参考截图风格）
- 左侧边栏：All / Recent / Inbox（带计数）→ Collections（+新建，彩色圆点+计数）→ Tags（+计数）
- 顶栏：搜索框（FTS：title/summary/content/tags）+ 类型过滤 chips（All/Images/Videos/Sites/Notes）
- 主体：瀑布流卡片。图片/视频显缩略图；link 显 og 图（无则 favicon/域名首字母块）+ 标题 + 摘要；卡片底部：集合徽标 + 标签
- 粘贴反馈：新卡片立即出现，enriching 状态显小 spinner
- 双击卡片：link 打开浏览器，image/video QuickLook，text 显示详情弹层（第一阶段从简）
- 拖条目到侧边栏集合 = 手动归类（记录反馈）
- ⌘K 中控面板（浮动玻璃面板）：搜索 + AI 问答（⌘⏎）+ 剪贴板快速收纳。打开时检测剪贴板（changeCount 追踪），有可收纳内容则显示预览卡（类型图标+内容预览）：⏎ 快速添加、⌘⏎ 添加（含 AI 增强）、ESC/×/输入即忽略且同一 changeCount 不再提示；面板内 ⌘V 与主窗口走同一条 ingest 路径

## 技术
- XcodeGen 生成 `pit.xcodeproj`；target: macOS 15+, arm64, SwiftUI lifecycle, bundle id `local.pit`
- 依赖（SPM）：GRDB.swift。全局热键第二阶段再引 KeyboardShortcuts
- Keychain 存 API key（service: `local.pit.providers`）
- AI HTTP：URLSession + JSON；OpenAI 兼容 chat/completions 为通用路径，Anthropic/Gemini 各自适配器
- 沙盒：关闭（开发期直接跑；后续分发再评估）

## 第一阶段不做
全局热键、视频理解、embedding/语义搜索、MCP、标签学习、多类型混合集合
