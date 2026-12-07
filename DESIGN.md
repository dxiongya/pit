# pit 设计规范（DESIGN）

本文档是 pit 所有 UI 工作的**强制规范**。所有数值必须与代码中的 token 一致——以
`pit/UI/Theme.swift`（`Theme` / `Palette` / `Motion`）为唯一实现来源；改规范必须同时改
代码，反之亦然。设计语言：深色近黑 + 珊瑚橙点缀（Pixcall 风格收藏工具），仅深色主题。

## 1. 色彩 tokens

| Token | 值 | 用途 |
| --- | --- | --- |
| `Colors.bg` | `#1B1B1E` | 主窗口 / sheet 背景 |
| `Colors.sidebar` | `#17171A` | 侧边栏实色兜底（侧边栏实际用 `.regularMaterial` 玻璃底，见 3.5） |
| `Colors.surface` | `#26262B` | 卡片、搜索面板、toast、设置行 |
| `Colors.surfaceHover` | `white 3%` | 叠加在 surface 上的 hover 提亮 |
| `Colors.field` | `white 6%` | 输入框、chip、标签底、弱填充 |
| `Colors.fieldActive` | `white 10%` | chip 选中态底色 |
| `Colors.strokeSubtle` | `white 8%` | 默认描边（卡片、输入框、分隔） |
| `Colors.strokeHover` | `white 18%` | hover 描边 |
| `Colors.strokeActive` | `white 25%` | chip 选中态描边 |
| `Colors.accent` | `#F26D5A` | 珊瑚橙：侧边栏选中胶囊、primary 按钮、高亮链接 |
| `Colors.success` | `#32D74B` | 测试通过等成功态 |
| `Colors.error` | `#FF453A` | 错误、失败态 |

- 文字颜色用 SwiftUI 语义色：`.primary`（近白）/ `.secondary`（灰）/ `.tertiary`（更弱的灰），不要自己调灰色 hex。
- 类型圆点（`TypeColors`）：image `#FF375F` / video `#BF5AF2` / link `#64D2FF` / text `#FFD60A`。
- 集合默认色板（`Palette.swatches`，新建集合弹窗可选）：`#FF375F #FF9F0A #FFD60A #32D74B #64D2FF #0A84FF #BF5AF2 #8E8E93`。
- 全局 `AccentColor` 资产（Assets.xcassets）= `#F26D5A`，系统控件（Picker、链接色、List 默认选中）全部落到珊瑚橙。

## 2. 字体层级（SF 系统字体，SwiftUI 样式）

| 层级 | 样式 | 颜色 |
| --- | --- | --- |
| Sheet/面板标题 | `.title3` semibold（`Fonts.sheetTitle`） | primary |
| 卡片标题 / 结果行标题 | `.body` semibold（`Fonts.cardTitle`） | primary，最多 2 行 |
| 正文 / 按钮 / 顶栏 chip | `.callout`（`Fonts.body`） | primary |
| 摘要 / 说明 / 时间 | `.caption`（`Fonts.caption`，摘要 lineSpacing 2） | secondary |
| 计数 / 小徽标 | `.caption2` monospacedDigit（`Fonts.count`，等宽数字对齐） | secondary |
| 侧边栏分区标题 | `.caption` medium（`Fonts.sectionHeader`） | secondary |
| 侧边栏行 / 顶栏搜索框 | `.body`（`Fonts.sidebarRow`） | primary |
| 空态 | SF Symbol 44pt tertiary + `.title2` secondary + `body` tertiary |

## 3. 间距、圆角与布局指标

- 8pt 网格：仅允许 4 的倍数。`Spacing.xs=4 sm=8 md=12 lg=16 xl=20 xxl=24`。
- 圆角（`Radius`）：卡片 12；浮动面板（⌘K）18；控件（按钮、输入框、设置行）8；chip / 标签 / toast 用胶囊（Capsule）。
- 布局指标（`Layout`）：侧边栏宽度 min 250 / ideal 260 / max 320，行高 36，行图标 14pt；网格列宽 240–340、间距 20；`contentMargin` = 20 为统一内容边距（顶栏左右、网格卡片四周、chips 右缘全部对齐到它）；顶栏搜索框高 33。
- 按钮内边距：水平 16、垂直 6。卡片内边距：水平 12、上 10 下 10。Sheet 内边距 20。侧边栏分区 header 顶部 8pt 内边距（macOS List 不支持 `listSectionSpacing`，用它换分区间留白）。
- 窗口：默认尺寸 1200×760（每次启动生效——持久化绕过详见 PitApp 注释）。
- 侧边栏头部：品牌行与红绿灯同一水平带（红绿灯左侧，品牌紧跟其右，左侧留 76pt 避让），品牌图标 22×22 圆角 6 + "pit" `.headline`。

## 3.5 材质与玻璃感（Liquid Glass 风格的 macOS 15 模拟）

原则：**玻璃只用于浮层和导航 chrome（侧边栏、顶栏输入区、浮动面板、toast），内容区（卡片网格背景、卡片本体）保持实色**，避免全屏玻璃造成混乱。实现一律用 SwiftUI Material（不用 macOS 26 原生 glass API）：

| 组件 | 材质 | 描边 | 投影 |
| --- | --- | --- | --- |
| 侧边栏 | `.regularMaterial` | 底部分隔用 `.bar` + Divider 50% | 无 |
| ⌘K 搜索面板 | `.ultraThinMaterial`，圆角 18 | `strokeHover`（白 18%） | 黑 40%，radius 30，y 10（SwiftUI shadow，NSPanel `hasShadow=false`） |
| 顶栏搜索框 / chip | `.thinMaterial` | `strokeSubtle` / 选中 `strokeActive` | 无 |
| 面板内输入框 | `.thinMaterial`，圆角 10 | `strokeSubtle` | 无 |
| Toast | `.regularMaterial` 胶囊 | `strokeHover` | 黑 30%，radius 10，y 4 |
| 卡片 | 实色 `surface`（不玻璃） | `strokeSubtle` / hover `strokeHover` | 黑 30%，radius 10，y 4 |
| 侧边栏选中行 | 珊瑚橙 18% 填充胶囊（玻璃感微透） | accent 35% | 无 |

## 4. 组件规范

- **侧边栏**：玻璃底（`.regularMaterial`）；品牌行与红绿灯同一水平带（见 §3 布局指标）。行三态：默认透明；hover 白 5%；选中珊瑚橙 18% 填充 + 35% 描边胶囊（圆角 8），选中行图标/`#` 转珊瑚橙，计数 70% 透明度。分区标题用 `sectionHeader` 样式；Inbox 只出现在顶部区，集合区不再重复。底部状态栏：6px 状态点 + caption 提示 + 右侧设置按钮，`.bar` 底 + 顶部分隔线。
- **类型过滤 chip**：玻璃胶囊（`.thinMaterial`）+ `strokeSubtle` 描边 + 类型色圆点（7px）+ 白字 + `count` 计数；选中态叠 `fieldActive` + `strokeActive` 描边，**不做填充色变**。内边距水平 12、垂直 7。
- **卡片**：`surface` 底 + `strokeSubtle` 描边，圆角 12，柔和投影（黑 30% / r10 / y4）；hover 时叠 `surfaceHover` + 描边升 `strokeHover`（只改颜色，不做位移/缩放）。图片区在顶部，标题/摘要按字体层级，底部集合徽标 = 6px 圆点 + 名（`count` 样式），标签为 `#name` 小胶囊（`field` 底）。
- **按钮**：primary = `pitPrimary`（珊瑚橙填充，圆角 8，白字，禁用 40% 透明）；secondary = `pitSecondary`（`field` 底 + `strokeSubtle` 描边）；工具性小按钮（+、垃圾桶、眼睛）用 `.borderless`。
- **输入框**：顶栏搜索框 `.thinMaterial` + `strokeSubtle`、高 33、字号 `sidebarRow`；表单内用 `.roundedBorder` 系统样式。
- **Sheet / 弹层**：背景 `bg`，内边距 20，标题 `sheetTitle`；主确认按钮用 `pitPrimary` 放右侧，取消用 `pitSecondary`。
- **搜索面板（⌘K）**：玻璃浮层（见 3.5），宽 640；选中行 = accent 25% 底圆角 8。
- **Toast**：玻璃胶囊（见 3.5），底部居中，3 秒自动消失（可取消 Task）。
- **空态**：SF Symbol 44pt tertiary + 标题 `.title2` secondary + 说明 `body` tertiary。
- **窗口**：hiddenTitleBar，标题栏与内容融为一体，不显示独立标题文字。

## 5. 动效

唯一动画来源是 `Motion` 枚举：`uiSpring` / `uiSpringFast`（临界阻尼 spring）与
`easeOut150/200/250`，全部 ≤300ms、ease-out。凡位移动画必须读
`accessibilityReduceMotion` 降级为淡入淡出或瞬换（View 内读环境值，Model 层读
`NSWorkspace.shared.accessibilityDisplayShouldReduceMotion`）。键盘高频操作（⌘K 开合、
列表导航）不做动画。

## 6. Do / Don't

- **Don't** 出现系统默认蓝：一切 accent 走 `#F26D5A`（资产 + token 双保险）。
- **Don't** 用实色灰边框；描边一律半透明白（`strokeSubtle` / `strokeHover` / `strokeActive`）。
- **Don't** 做 hover 位移 / 缩放 / 阴影跳动；hover 只改颜色与描边。
- **Don't** 绕过 `Motion` 自造时长/曲线；不要 ease-in。
- **Don't** 在卡片网格做 stagger、不用 matchedGeometryEffect、计数数字不做滚动动画。
- **Do** 新组件先查本规范有没有对应 token，没有再补 token 并同步本文档。
