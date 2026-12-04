# Furlr 架构设计与详细实施方案

## 1. 项目概览与设计原则

**Furlr** 是一款专为个人高效使用打造的原生 macOS 轻量截屏工具。采用 **「极简核心底座 + 可插拔功能模块」** 架构：除了最基础的**区域框选截屏 + 二次拖动/编辑/撤销**常驻外，其余所有标注工具、调色板及手动纵向长截屏均为**可插拔模块**，可在内置「设置中心」随时开关——关闭的功能不占工具栏空间、不拦截快捷键、不分配额外内存缓存；最终结果一键直达系统剪贴板，不落盘、不留历史记录。

### 核心设计约束
- **目标平台**：macOS 27（Golden Gate，当前本机环境 `macOS 27.0.1` / `Swift 6.3.2`），无历史系统兼容包袱。
- **纯原生技术栈**：`AppKit`（多屏遮罩窗口、事件穿透、高精度绘图交互）+ `SwiftUI`（动态悬浮工具栏、设置中心）+ `ScreenCaptureKit`（零延迟静帧抓取与区域视频流）+ `Vision` / `CoreImage` / `CoreGraphics` / `Translation`（图像配准拼接、OCR、表格解析、前景抠图、离线翻译与离屏合成）。
- **统一系统内置图标（100% SF Symbols）**：全应用菜单栏、悬浮工具栏、设置中心与状态提示均采用 macOS 系统内置 **SF Symbols** 矢量符号，零外部图标资源文件，天然契合苹果原生设计语言并自适应 Retina 缩放与深浅色毛玻璃材质。
- **美观克制的原生主流 UI（拒绝过度设计）**：整体界面对齐 macOS 系统原生 HIG 与主流效率工具（如 CleanShot / Shottr）的简洁审美——采用标准毛玻璃材质（`.regularMaterial` / `.ultraThinMaterial`）、适度圆角（`10pt–12pt`）、`0.5pt` 细微内描边、系统默认 `SF Pro` 字体与标准间距；设置中心采用标准分组表单（`.grouped` `Form`），**不做花哨渐变、不做霓虹发光阴影、不堆砌冗余文字标签与炫技动画**，保持耐看、克制、零视觉干扰的工具质感。
- **可插拔微内核（Pluggable Kernel）**：核心底座与扩展功能通过 `FeatureRegistry` 解耦；关闭某模块时不仅从 UI 隐藏，其快捷键与底层资源（如马赛克滤镜纹理、长截屏视频流管线）也完全按需惰性加载。
- **阅后即焚（Zero-Trace）**：截屏数据全程纯内存处理，点击「确定」写入 `NSPasteboard.general` 后立即销毁帧缓冲与窗口纹理（仅轻量模块开关与热键偏好存入 `UserDefaults`）。
- **最小权限模型**：仅需系统 **「录屏与系统音频录音」** 一项权限；无需「辅助功能（Accessibility）」或磁盘目录读写权限。

---

## 2. 系统总体架构

### 2.1 核心底座与可插拔模块分层

```mermaid
flowchart TD
    subgraph SettingsAndRegistry["设置中心与插件注册中心 (Settings & Registry)"]
        SettingsUI["SettingsCenterWindow (设置中心 UI + 工具栏实时预览)"]
        Registry["FeatureRegistry (模块开关状态持久化 & 动态分发)"]
    end

    subgraph CoreKernel["核心不可关闭底座 (Core Baseline)"]
        AppDelegate["FurlrApp / AppDelegate (LSUIElement 常驻)"]
        Hotkey["HotkeyManager (全局热键监听)"]
        Coordinator["CaptureSessionCoordinator (会话状态机)"]
        SnapService["ScreenSnapshotService (多屏瞬时定格)"]
        OverlayWin["SelectionOverlayWindow (全屏框选 + 8 控制点微调)"]
        CanvasCore["AnnotationCanvasCore (选中 / 二次拖动 / 缩放控制点 / ⌘Z 撤销栈)"]
        Pasteboard["ClipboardWriter (Retina 离屏合成 + NSPasteboard 无痕写入)"]
    end

    subgraph PluggableModules["可插拔功能模块 (Pluggable Features - 按需开启)"]
        P_Rect["矩形框模块 (Rectangle)"]
        P_Arrow["箭头模块 (Arrow)"]
        P_Highlight["高亮模块 (Highlight)"]
        P_Text["文字描述模块 (Text)"]
        P_Mosaic["马赛克模块 (Mosaic + 惰性滤镜缓存)"]
        P_Palette["调色板与线宽模块 (Color & Stroke Picker)"]
        P_Scroll["手动纵向长截屏模块 (SCStream + ScrollStitcher + 穿透浮窗)"]
    end

    SettingsUI --> Registry
    Hotkey --> Coordinator
    Coordinator --> SnapService
    Coordinator --> OverlayWin
    OverlayWin --> CanvasCore
    CanvasCore --> Pasteboard

    Registry -.->|"动态挂载已启用模块"| OverlayWin
    Registry -.-> P_Rect
    Registry -.-> P_Arrow
    Registry -.-> P_Highlight
    Registry -.-> P_Text
    Registry -.-> P_Mosaic
    Registry -.-> P_Palette
    Registry -.-> P_Scroll
```

### 2.2 核心底座 vs. 可插拔功能边界矩阵

| 模块分类 | 模块标识 (`FeatureID`) | 默认状态 | 关闭后的系统行为（UI + 快捷键 + 资源） |
| :--- | :--- | :---: | :--- |
| **核心底座** | `core.selection`（框选与选区微调） | **常驻锁定** | 不可关闭；热键定格、自由框选、8 控制点调整、确定复制、`Esc` 取消始终可用 |
| **核心底座** | `core.manipulation`（二次拖动/编辑/撤销） | **常驻锁定** | 不可关闭；对画布上已创建的任何图元始终支持点选、拖动、缩放、删除与 `⌘Z` / `⇧⌘Z`（若所有标注模块均被关闭，工具栏上的撤销图标自动隐去以保持极简） |
| **标注插件** | `tool.rectangle`（矩形框） | 开启 | 工具栏移除 `□` 按钮，释放 `R` 快捷键 |
| **标注插件** | `tool.arrow`（箭头） | 开启 | 工具栏移除 `↗` 按钮，释放 `A` 快捷键 |
| **标注插件** | `tool.highlight`（高亮） | 开启 | 工具栏移除 `🖍` 按钮，释放 `H` 快捷键 |
| **标注插件** | `tool.text`（文字描述） | 开启 | 工具栏移除 `T` 按钮，释放 `T` 快捷键，不挂载内联 `NSTextView` |
| **标注插件** | `tool.mosaic`（马赛克） | 开启 | 工具栏移除 `▦` 按钮，释放 `M` 快捷键，**截屏时完全跳过 `CIPixellate` 全图纹理预生成（零额外显存/GPU 开销）** |
| **样式插件** | `ui.palette`（调色板与粗细） | 开启 | 工具栏移除色块与粗细切换器，所有已启用标注直接使用「设置中心」配置的默认颜色与粗细；此外若所有着色类标注均关闭，调色板也会自动折叠隐藏 |
| **采集插件** | `capture.scroll`（纵向长截屏） | 开启 | 工具栏移除 `📜 长截屏` 按钮，释放 `S` 快捷键，不初始化 `SCStream` 与 `ScrollStitcher` 拼接管线 |
| **标注插件（扩展）** | `tool.counter`（递增步骤序号 `①②③`） | 可选开启 | 关闭后移除序号按钮与快捷键；开启时单击自动放置递增圆章，删除自动重排并支持二次拖动改色 |
| **智能插件（扩展）** | `plugin.ocr`（离线 OCR 提字与二维码直读） | 可选开启 | 关闭后移除 `[文]` 按钮且不加载 `Vision` 文本/条码识别请求；开启时毫秒级离线提字或解析二维码进剪贴板 |
| **工作流插件（扩展）** | `plugin.pin`（屏幕悬浮贴图与半透明叠图对比） | 可选开启 | 关闭后移除 `[📌]` 按钮；开启时支持将选区/标注结果钉在屏幕最顶层、滚轮调透明度对比、`Esc` 无痕销毁 |
| **隐私插件（扩展）** | `plugin.smartRedact`（敏感信息一键智能打码） | 可选开启 | 关闭后隐藏脱敏按钮；开启时利用本地 `Vision` + 正则自动定位 Key/邮箱/手机号/IP 并生成可二次编辑的马赛克图元 |
| **调试插件（扩展）** | `plugin.inspector`（像素放大镜吸色与智能测距尺） | 可选开启 | 关闭后不渲染光标网格放大镜与边缘测距线；开启时支持像素级 `HEX` 吸色与元素间距自动测量 |
| **美化插件（扩展）** | `plugin.backdrop`（窗口智能磁吸抠图与渐变衬底） | 可选开启 | 关闭后仅纯手动拉框输出；开启时支持光标自动识别独立窗口（可选去阴影）并一键套上圆角阴影渐变背景板 |
| **结构提取（扩展）** | `plugin.tableExtract`（表格截图直转 Excel / Markdown） | 可选开启 | 关闭后隐藏 `[⊞ 提表格]`；开启时基于 `Vision` 文档结构解析行列，同时输出 TSV 与 Markdown 表格至剪贴板 |
| **视觉分割（扩展）** | `plugin.subjectLift`（一键主体免抠透明贴纸） | 可选开启 | 关闭后隐藏 `[✂️ 抠主体]` 且不调用神经网络分割；开启时基于 `VNGenerateForegroundInstanceMaskRequest` 输出透明底 Alpha PNG 至剪贴板 |
| **语言插件（扩展）** | `plugin.translate`（离线原位覆盖翻译 / 双语对照） | 可选开启 | 关闭后隐藏 `[译]` 且不初始化系统 `Translation` 会话；开启时纯本地免 Key 离线翻译外文并支持原位覆盖译文或复制译文 |

---

## 3. 核心功能详细技术方案

### 3.1 设置中心（Settings Center）与插件注册机制

#### 1. 统一插件协议与注册中心（`FeatureRegistry`）
为避免在工具栏、键盘监听和画布里散落硬编码 `if/else`，采用声明式模块注册设计：
- 定义 `PluggableFeature` 枚举（遵循 `CaseIterable, Codable, Identifiable`），集中管理每个可插拔模块的元数据（标题、SF Symbol 图标、功能说明、单键快捷键、所属分组、依赖关系）。
- `@Observable final class FeatureRegistry` 单例通过 `UserDefaults` 持久化启用集合 `enabledFeatures: Set<PluggableFeature>` 及默认样式配置：
  - 提供计算属性 `visibleAnnotationTools`、`isPaletteVisible`（自身开启 **且** 至少有一个着色类标注工具开启）、`isScrollCaptureEnabled`、`isUndoButtonVisible`（至少有一个标注工具开启）。
  - **状态自愈**：若用户在截屏中途打开设置关闭了当前正选中的画笔工具，`CaptureSessionCoordinator` 自动监听变更并将当前工具平滑回退至底座「指针选择模式（Pointer / Move）」。

#### 2. 设置中心界面设计（`SettingsCenterWindow`）
通过点击顶部菜单栏 `Furlr` 图标 → **「设置中心…（`⌘,`）」** 唤起独立原生设置窗口，包含三个清晰分页：

1. **功能模块（Features — 核心插拔面板）**：
   - **顶部底座说明卡**：展示常驻核心能力（框选截屏、二次拖动/编辑、`⌘Z` 撤销重做、剪贴板输出）。
   - **分组模块开关列表**：按「标注工具（矩形 / 箭头 / 高亮 / 文字 / 马赛克）」、「样式控件（调色板与线宽）」、「高级采集（手动纵向长截屏）」分组展示独立 `Toggle` 开关，并附带一键切换 **「全功能模式」 / 「纯净框选模式（一键全关）」** 快捷按钮。
   - **底部实时工具栏预览（Live Preview）**：内嵌真实渲染的 `FloatingToolbarView` 预览组件——每拨动一个开关，下方工具栏实时演示按钮增减与宽度自适应伸缩效果。
2. **通用与热键（General & Hotkey）**：
   - 全局截屏快捷键录制控件（默认 `⌘A`，点击即可按下任意自定义组合键替换；内置一键「临时挂起热键」菜单项，方便需要频繁使用系统全选 `⌘A` 时快速切换）。
   - 开机自启动开关（基于 `SMAppService.mainApp`）。
   - 系统录屏权限状态检测与一键跳转授权按钮。
3. **默认样式（Defaults）**：
   - 默认标注颜色、默认线宽档位与默认字号（当「调色板」插件被关闭时，标注工具直接沿用此处设定的默认样式）。
   - 高亮工具形态：默认采用**荧光笔自由涂抹（按住 `Shift` 锁定水平直线涂抹）**，并在设置中心支持切换为矩形半透明色块及调节马赛克颗粒大小。

---

### 3.2 全局热键与瞬时定格框选（核心底座）
1. **无感常驻**：`Info.plist` 设置 `LSUIElement = YES`，不驻留 Dock、不进 `⌘Tab` 列表，截屏时不抢占原窗口激活态。
2. **热键响应与画面冻结**：
   - 使用 Carbon `RegisterEventHotKey` 注册全局热键。
   - 按下瞬间并发调用 `SCScreenshotManager.captureImage(contentFilter:configuration:)` 抓取所有在线 `NSScreen` 的原生 Retina 静态帧（保留原显示器 `CGColorSpace`）。
3. **多屏遮罩与 8 点微调**：
   - 全屏无边框 `NSPanel` 展示冻结画面 + 选区外 `rgba(0,0,0,0.45)` 暗色蒙版 + 光标旁实时 `W × H` 像素尺寸角标。
   - 松开鼠标后进入选区确认态，处于指针模式时可通过选区四边四角的 **8 个控制手柄**自由微调范围或平移选区；若关闭了全部扩展模块，此时直接按 `Return` 或点工具栏仅有的 `[✓ 确定]` 即可秒进剪贴板。

---

### 3.3 统一内置图标规范（SF Symbols）与动态自适应悬浮工具栏

全工程不引入任何第三方图标库或位图素材，统一使用经本机 `macOS 27.0.1` 实测验证的 **SF Symbols** 内置语义图标：

| 功能 / 入口 | SF Symbol 标准名称 | 含义说明 |
| :--- | :--- | :--- |
| 菜单栏常驻图标 | `viewfinder` | 取景器，简洁克制符合截屏定位 |
| 指针选择 / 二次移动 | `cursorarrow` | 底座默认选中与拖拽模式 |
| 矩形框标注 | `rectangle` | 矩形选框描边 |
| 箭头标注 | `arrow.up.right` | 指向箭头 |
| 高亮标注 | `highlighter` | 荧光涂抹笔 |
| 文字描述 | `character.textbox` | 文本框批注 |
| 马赛克打码 | `checkerboard.rectangle` | 像素棋盘格打码 |
| 递增步骤序号 | `1.circle` | 步骤圆章编号 |
| 调色板 / 线宽切换 | `paintpalette` / `lineweight` | 颜色选择与线条粗细档位 |
| 手动纵向长截屏 | `arrow.up.and.down.text.horizontal` | 纵向滚动长文采集 |
| 离线 OCR / 二维码 | `text.viewfinder` / `qrcode.viewfinder` | 框选识字与扫码 |
| 表格提取 | `tablecells` | 还原行列单元格结构 |
| 主体免抠贴纸 | `sparkles.rectangle.stack` | 智能前景分离抠图 |
| 离线翻译 | `translate` | 原生多语种互译 |
| 屏幕悬浮贴图 | `pin` | 钉在桌面最顶层 |
| 智能隐私脱敏 | `eye.trianglebadge.exclamationmark` | 敏感信息自动遮蔽 |
| 像素放大镜吸色 | `eyedropper.halffull` | 像素级取色与标尺检测 |
| 窗口磁吸与衬底 | `macwindow` | 独立窗口识别与套壳美化 |
| 撤销 / 重做 / 取消 / 确定 / 设置 | `arrow.uturn.backward` / `arrow.uturn.forward` / `xmark` / `checkmark` / `gearshape` | 标准系统通用操作符号 |

工具栏（`FloatingToolbarView`）基于 `FeatureRegistry` 动态计算可见区块，自动隐藏空分组与多余分隔线，宽度随开启模块数平滑收缩：

- **常规核心模块开启态**：
  ```text
  ┌────────────────────────────────────────────────────────────────────────────────────────┐
  │ [rectangle] [arrow.up.right] [highlighter] [character.textbox] [checkerboard.rectangle] │ ●●●● [lineweight] │ [scroll] │ [undo] [xmark] [checkmark] │
  └────────────────────────────────────────────────────────────────────────────────────────┘
  ```
- **仅开启「矩形 + 箭头」（关闭调色板、长截屏及其他工具）**：
  ```text
  ┌──────────────────────────────────────────────────────────┐
  │ [rectangle] [arrow.up.right] │ [undo] [xmark] [checkmark] │
  └──────────────────────────────────────────────────────────┘
  ```
- **全部可插拔模块关闭（极致纯净框选态）**：
  ```text
  ┌─────────────────────┐
  │ [xmark] [checkmark] │
  └─────────────────────┘
  ```

---

### 3.4 非破坏性矢量标注与二次编辑底座

所有标注对象统一建模为不可变值结构体 `struct AnnotationItem: Identifiable, Equatable, Sendable`，画布底层持有只读原图 `CGImage`，上层实时矢量化绘制图元列表：

| 模块 | 图元核心数据 | 创建与底座二次编辑能力 | 渲染与按需加载细节 |
| :--- | :--- | :--- | :--- |
| **矩形框** | `rect: CGRect`, `color`, `lineWidth` | 拖拽创建；点选边框平移，**8 个控制手柄**二次缩放宽高 | 2pt 微圆角抗锯齿矢量描边 |
| **箭头** | `start: CGPoint`, `end: CGPoint`, `color`, `scale` | 起点拖向终点；选中后拖拽**首尾 2 个控制点**转向/伸缩，拖箭身整体平移 | 流线型楔形箭身（细尾渐宽至箭簇） |
| **高亮** | `points: [CGPoint]` 或 `rect: CGRect`, `color` | 默认**自由涂抹，按住 `Shift` 锁定水平直线涂抹**（设置中心亦可切为矩形拉框）；画完可二次拖动/缩放/改色 | **`.multiply` 正片叠底混合模式**，底层黑字清晰锐利不发灰 |
| **文字描述** | `origin: CGPoint`, `text: String`, `fontSize`, `color` | 点击弹出内联透明 `NSTextView`；**单击自由拖动位置，双击二次改字**，拖角点缩放字号 | 原生 `CoreText` 矢量排版，支持多行与中英混排 |
| **马赛克** | `rect: CGRect`, `pixelScale: CGFloat` | 拉框打码；**画完后同样支持点选拖动打码框位置、缩放范围或删除** | **惰性非破坏实现**：仅在 `tool.mosaic` 模块启用且首次使用时生成 `CIPixellate` 缓存层，按图元区域 `clip` 蒙版裁切绘制 |

- **调色联动**：选中任意已有图元后点击调色板（若已启用），直接实时变更该图元颜色并计入撤销栈。
- **快照式撤销重做栈（`Undo / Redo`）**：每次鼠标释放、移动缩放完成、改字提交、改色或按 `⌫` 删除时，将轻量 `[AnnotationItem]` 数组压入快照栈，`⌘Z` / `⇧⌘Z` 零误差瞬时回溯。

---

### 3.5 手动纵向长截屏方案（`capture.scroll` 模块开启时可用）

```mermaid
flowchart LR
    Start["点击工具栏「长截屏」"] --> Lock["锁定选区横向 X / Width，遮罩开启鼠标穿透"]
    Lock --> Stream["启动 SCStream 裁剪选区 30fps 采样"]
    Stream --> Gate{"静止帧过滤"}
    Gate -->|"发生滚动"| Strip["剥离右侧滚动条 + 识别固定顶栏/底栏"]
    Strip --> Vision["Vision 硬件加速求纵向位移 Δy"]
    Vision --> Stitch["过滤回滚抖动 + 增量无缝拼接新内容带"]
    Stitch --> HUD["右侧独立浮窗实时刷新长图缩略预览"]
    HUD -->|"点「去标注」"| Editor["弹出可滚动长图标注视口 (复用全部已启用标注模块)"]
    HUD -->|"点「确定」"| Clip["直接合成写入剪贴板并销毁缓冲"]
```

1. **原生滚动穿透**：点击「长截屏」后，遮罩窗口切换为高亮呼吸边框并设 `ignoresMouseEvents = true`，用户触控板/滚轮操作直接穿透到底层任意应用；右侧（空间不足自动贴左侧）挂载独立控制小浮窗实时展示长图缩略图与当前高度。
2. **智能去重拼接（`ScrollStitcher`）**：
   - 自动识别顶部吸顶栏（Sticky Header）与底部悬浮栏（Sticky Footer），顶栏仅保留首帧、底栏仅在收尾时封底贴合；配准时忽略最右侧 `14pt` 滚动条轨道。
   - 基于 `VNTranslationalImageRegistrationRequest` 计算帧间精确平移量 $\Delta y$，发生轻微向上回滚时自动挂起等待越过底边游标后再续接，防止画面重影或重复条带。
3. **长图标注无缝衔接**：点击「去标注」后在屏幕中央打开自适应可滚动视口 `LongImageEditorWindow`，根据 `FeatureRegistry` 当前开启的标注模块提供完全一致的画框、箭头、高亮、文字、马赛克与二次拖动撤销体验。

---

### 3.6 纯剪贴板输出与无痕回收

点击 **「✓ 确定」**（或按 `Return` / `⌘C`）后：
1. `CompositeRenderer` 按原图物理像素分辨率与原始 `CGColorSpace` 离屏合成底图与所有图元，确保 2x Retina 极致清晰。
2. `ClipboardWriter` 清空并写入 `NSPasteboard.general`（同时提供 `.png` 数据与带正确点尺寸的 `NSImage`，兼容微信、飞书、Slack、Figma、Notion 等全部粘贴目标）。
3. 立即销毁窗口、静帧纹理、马赛克缓存与长截屏拼接缓冲，绝不在磁盘生成临时文件或历史记录。

---

## 4. 工程目录结构规划

工程基于原生 `Swift Package Manager`（`Package.swift` + 本地一键打包签名 `Furlr.app` 脚本，兼容 CommandLineTools 与 Xcode）按核心底座与可插拔模块清晰分包：

```text
Furlr/
├── Package.swift / Furlr.xcodeproj
├── Sources/Furlr/
│   ├── App/
│   │   ├── FurlrApp.swift                  # 菜单栏入口 (MenuBarExtra + 设置中心入口)
│   │   ├── AppDelegate.swift               # LSUIElement 常驻、权限检测与生命周期
│   │   └── CaptureSessionCoordinator.swift # 截屏主状态机调度中心
│   ├── CoreSettings/
│   │   ├── PluggableFeature.swift          # 可插拔功能枚举与模块元数据定义
│   │   ├── FeatureRegistry.swift           # 模块开关状态管理、依赖联动与默认样式持久化
│   │   └── SettingsCenterWindow.swift      # 设置中心独立窗口（模块插拔页 + 实时工具栏预览 + 热键页）
│   ├── Hotkey/
│   │   └── HotkeyManager.swift             # Carbon 全局热键注册与自定义快捷键录制
│   ├── Capture/
│   │   ├── ScreenSnapshotService.swift     # [核心底座] ScreenCaptureKit 多屏瞬时静帧抓取
│   │   ├── RegionStreamService.swift       # [长截屏插件] SCStream 选区局部帧流采集
│   │   └── ScrollStitcher.swift            # [长截屏插件] Vision 位移配准与顶底栏剔除拼接器
│   ├── OverlayUI/
│   │   ├── SelectionOverlayWindow.swift    # [核心底座] 全屏冻结遮罩窗口与穿透切换
│   │   ├── SelectionView.swift             # [核心底座] 选区拉框、8 控制点微调与尺寸角标
│   │   ├── FloatingToolbarView.swift       # [动态插拔] 按 FeatureRegistry 实时裁剪渲染的工具栏
│   │   ├── ScrollCaptureHUDView.swift      # [长截屏插件] 实时长图预览与停止控制浮窗
│   │   └── LongImageEditorWindow.swift     # [长截屏插件] 超长图可滚动标注窗口
│   ├── Annotation/
│   │   ├── AnnotationItem.swift            # 图元模型与几何命中测试（框/箭头/高亮/字/马赛克）
│   │   ├── AnnotationDocument.swift        # [核心底座] 选中拖拽/缩放状态与快照式 Undo/Redo 栈
│   │   ├── AnnotationCanvasView.swift      # [核心底座+插件分发] 交互画布与内联文本输入
│   │   └── CompositeRenderer.swift         # Retina 离屏合成器（含按需惰性马赛克滤镜）
│   ├── Output/
│   │   └── ClipboardWriter.swift           # [核心底座] NSPasteboard 写入与资源销毁
│   └── Resources/
│       └── Info.plist                      # LSUIElement = YES & 录屏权限描述
└── Tests/FurlrTests/
    ├── FeatureRegistryTests.swift          # 插件开关联动与工具栏动态可见性单元测试
    ├── AnnotationDocumentTests.swift       # 二次拖动编辑与撤销重做栈单元测试
    └── ScrollStitcherTests.swift           # 纵向位移计算与固定顶底栏拼接单元测试
```

---

## 5. 分阶段开发实施路线（Milestone Plan）

| 阶段 | 目标里程碑 | 交付验证内容 |
| :--- | :--- | :--- |
| **M1：核心底座 + 设置中心与插件框架** | 完成菜单栏常驻、全局热键（默认 `⌘A` 可改）、「设置中心（含功能插拔开关与实时工具栏预览）」、多屏定格框选（8 控制点）与确定写入剪贴板 | 可在设置中心自由开关各模块并实时看到工具栏变化；全关时即为超纯净框选秒复制工具 |
| **M2：5 类可插拔标注 + 二次编辑撤销引擎** | 实现矩形、箭头、高亮、文字、惰性马赛克及可插拔调色板，打通底座点选拖动、控制点缩放、改色与 `⌘Z` 撤销重做 | 任意开启的标注工具画完均可二次拖动、编辑、改色与撤销；关闭任意工具后立即从工具栏消失且不占资源 |
| **M3：可插拔手动纵向长截屏** | 完成鼠标穿透边框、`SCStream` 选区流采集、`ScrollStitcher` 智能去顶底栏拼接、实时预览浮窗与长图滚动标注窗口 | 开启长截屏模块时可手动下滑网页/聊天窗口拼出无缝长图并衔接二次标注；关闭模块时完全隐藏 |
| **M4：细节打磨与内存压测** | 完善开机自启、屏幕边缘工具栏自动翻转避让、复制完成轻反馈及纯内存零泄漏验证 | 连续多次框选、标注与超长图拼接后内存瞬间回落至常驻基线，日常手感干脆利落 |
| **M5：原生亮点扩展插件包（第一批）** | 按可插拔规范接入：`tool.counter`（递增序号贴纸）、`plugin.ocr`（离线 OCR + 二维码直读）、`plugin.pin`（悬浮贴图半透明对比）、`plugin.smartRedact`（敏感字段自动生成可编辑马赛克）、`plugin.inspector`（放大镜吸色与像素测距尺）、`plugin.backdrop`（窗口磁吸抠图与美观衬底） | 6 项扩展均可在设置中心独立开关，关闭态零 UI 干扰与零额外内存占用，开启态全部纯本地无痕运行 |
| **M6：高阶原生 AI 视觉与翻译插件包** | 按可插拔规范接入：`plugin.tableExtract`（表格结构还原 TSV/Markdown）、`plugin.subjectLift`（一键前景主体免抠透明 PNG）、`plugin.translate`（原生 `Translation` 离线原位翻译与双语复制） | 表格粘贴进 Excel/Notion 行列精准还原，抠图自带平滑透明通道，外文界面离线秒翻且零第三方 API 依赖 |

---

## 6. 系统原生 API 可行性核验清单（已在 macOS 27.0.1 SDK 编译验证）

文档内规划的**全部核心底座与可插拔扩展模块均 100% 基于 macOS 原生公开框架实现**，零第三方 SDK、零私有 API（Private API）、零外部命令行工具依赖：

| 功能模块 | 所属原生框架 | 关键原生类型 / 接口签名 | 原生边界说明与工程处理 |
| :--- | :--- | :--- | :--- |
| 菜单栏常驻与开机自启 | `AppKit`, `ServiceManagement` | `NSStatusBar.system`, `SMAppService.mainApp` | `LSUIElement = YES` 原生隐藏 Dock 图标 |
| 全局热键（默认 `⌘A`） | `Carbon.HIToolbox` | `RegisterEventHotKey`, `UnregisterEventHotKey` | 免辅助功能权限；**当进入应用内文字标注输入框或设置中心时自动临时解绑 `⌘A`**，防止打字全选时误触发截屏 |
| 多屏静帧抓取 & 窗口磁吸无阴影抠图 | `ScreenCaptureKit`, `CoreGraphics` | `SCScreenshotManager.captureImage`, `SCShareableContent`, `SCStreamConfiguration.ignoreShadowsSingleWindow` | 仅需系统「录屏」权限；原生支持单窗口无阴影独立截取与多显示器原始色彩空间保留 |
| 手动长截屏穿透与拼接 | `AppKit`, `ScreenCaptureKit`, `Vision` | `NSWindow.ignoresMouseEvents`, `SCStream`, `VNTranslationalImageRegistrationRequest(targetedCIImage:)` | 原生鼠标滚轮穿透，Apple Silicon 硬件加速计算帧间位移 |
| 矢量标注、正片叠底高亮与惰性马赛克 | `CoreGraphics`, `CoreText`, `CoreImage` | `CGContext`, `CGBlendMode.multiply`, `NSTextView`, `CIFilter.pixellate()` | 纯内存矢量合成，马赛克仅在模块开启且首次绘制时惰性生成滤镜层 |
| 离线 OCR 与二维码直读 | `Vision` | `VNRecognizeTextRequest` (`.accurate`), `VNDetectBarcodesRequest` | 原生支持中英混排离线高精度识别（含任意扫描版/加密 PDF 屏幕画面） |
| 敏感信息智能打码 | `Vision`, `Foundation` | `VNRecognizeTextRequest` + `NSDataDetector` + Swift `Regex` | 原生定位手机号/邮箱/链接/Key 的字符级包围盒并转为可编辑马赛克图元 |
| 像素放大镜吸色与测距尺 | `CoreGraphics`, `AppKit` | `CGImage` 内存 `CGDataProvider` 像素直读 | 直接从已定格的 Retina 内存帧采样像素色值与边缘距离，零额外系统调用 |
| 屏幕悬浮贴图对比 | `AppKit` | `NSPanel` (`.floating` 层级, `alphaValue` 透明度控制) | 原生无边框顶置面板，关闭窗口即刻释放内存 |
| 表格截图转 Excel/Markdown | `Vision` | `RecognizeDocumentsRequest`, `DocumentObservation.Container.Table` | macOS 26+ 原生表格结构化识别，直接提取 `rows` / `columns` 单元格文本 |
| 一键主体免抠透明贴纸 | `Vision`, `CoreImage` | `VNGenerateForegroundInstanceMaskRequest`, `CIFilter.blendWithMask()` | ANE 神经网络前景实例掩码分割，合成透明通道 PNG 直进剪贴板 |
| 离线原位翻译 / 双语对照 | `Translation`, `SwiftUI` | `TranslationSession`, `LanguageAvailability`, `.translationTask(_:action:)` | 原生调用系统离线词库；首次使用某语种若系统未安装词包，通过 `LanguageAvailability` 触发一次系统原生词包下载即可永久离线使用 |
| 系统剪贴板无痕写入 | `AppKit`, `UniformTypeIdentifiers` | `NSPasteboard.general`, `NSBitmapImageRep` (`.png`) | 同时写入 PNG 数据与点尺寸元数据，确保各软件 Retina 1:1 清晰粘贴 |
