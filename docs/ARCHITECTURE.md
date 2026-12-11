# Furlr 架构设计与详细实施方案

## 1. 项目概览与设计原则

**Furlr** 是一款专为个人高效使用打造的原生 macOS 轻量截屏工具。采用 **「极简核心底座 + 可插拔功能模块」** 架构：除了最基础的**区域框选截屏 + 二次拖动/编辑/撤销**常驻外，其余所有标注工具、调色板及手动纵向长截屏均为**可插拔模块**，可在内置「设置中心」随时开关——关闭的功能不占工具栏空间、不拦截快捷键、不分配额外内存缓存；最终结果一键直达系统剪贴板，不落盘、不留历史记录。

### 核心设计约束
- **目标平台**：macOS 27（Golden Gate，当前本机环境 `macOS 27.0.1` / `Swift 6.3.2`），无历史系统兼容包袱。
- **纯原生技术栈**：`AppKit`（多屏遮罩窗口、事件穿透、高精度绘图交互）+ `SwiftUI`（动态悬浮工具栏、设置中心）+ `ScreenCaptureKit`（零延迟静帧抓取与区域视频流）+ `Vision` / `CoreImage` / `CoreGraphics`（图像配准拼接、OCR、表格解析、前景抠图与离屏合成）。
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
| **核心底座** | `core.selection`（框选与选区微调） | **常驻锁定** | 不可关闭；热键定格（默认 `⌃Z`，支持自由录制）、自由框选、未标注前支持选区内悬停 1 秒拖拽重定位与 8 控制点/方向键微调，**一旦存在标注即自动锁定选区位置与尺寸**；确定复制、`Esc` 取消始终可用 |
| **核心底座** | `core.manipulation`（二次编辑与撤销） | **常驻锁定** | 不可关闭；工具栏已移除独立指针按钮（点击激活中的画笔再次退出即可回到空闲态），点击画布上已有图元仍支持选中/编辑/删除与 `⌘Z` / `⇧⌘Z` |
| **标注插件** | `tool.rectangle`（矩形框） | 开启 | 工具栏移除 `□` 按钮，释放 `R` 快捷键 |
| **标注插件** | `tool.arrow`（箭头） | 开启 | 工具栏移除 `↗` 按钮，释放 `A` 快捷键 |
| **标注插件** | `tool.highlight`（高亮） | 开启 | 工具栏移除 `🖍` 按钮，释放 `H` 快捷键 |
| **标注插件** | `tool.text`（文字描述） | 开启 | 工具栏移除 `T` 按钮，释放 `T` 快捷键，不挂载内联 `NSTextView` |
| **标注插件** | `tool.mosaic`（马赛克） | 开启 | 工具栏移除 `▦` 按钮，释放 `M` 快捷键，**截屏时完全跳过 `CIPixellate` 全图纹理预生成（零额外显存/GPU 开销）** |
| **样式插件** | `ui.palette`（颜色与样式弹窗） | 开启 | 工具栏收敛为单一 `28×28` 当前色块图标，点击展开预设色盘 + **RGB 自由取色（系统 ColorPicker + R/G/B 连续无刻度滑块）** + 线条粗细 + **`12px–32px` 无刻度实时字号滑块**；关闭后隐藏入口并沿用设置中心默认样式 |
| **采集插件** | `capture.scroll`（纵向长截屏） | 开启 | 工具栏移除长截屏按钮，释放 `S` 快捷键，不初始化 `SCStream` 与 `ScrollStitcher`；开启态下 HUD 与长图标注窗口确认按钮自动合并「复制到剪贴板 + 同步存入工作台（若工作台已开启）」 |
| **标注插件（扩展）** | `tool.counter`（递增步骤序号 `①②③`） | 可选开启 | 关闭后移除序号按钮与快捷键；开启时单击自动放置递增圆章，**悬停已有序号时自动切换为拖拽手形光标并在右上角浮现迷你 `×` 关闭按钮（点击删除并自动重排剩余编号）**，支持直接拖动定位与 `⌫` / `⌘Z` / `⇧⌘Z` 撤销重做及二次改色 |
| **智能插件（扩展）** | `plugin.ocr`（离线 OCR 提字与二维码直读） | 可选开启 | 关闭后移除 `[文]` 按钮且不加载 `Vision` 文本/条码识别请求；开启时毫秒级离线提字或解析二维码进剪贴板 |
| **工作流插件（扩展）** | `plugin.pin`（屏幕悬浮贴图与半透明叠图对比） | 可选开启 | 关闭后移除 `[📌]` 按钮；开启时默认置顶贴靠当前屏幕**右上角**（多贴图自动错位级联），顶部提供克制的半透明抓手栏提示「可拖动 · 滚轮调透明 · Esc 取消」；**实时拖动边界约束在 X/Y 轴最多允许对应宽高的一半被屏幕边缘截断**（防止误拖出屏幕外丢失），获焦后按 `Esc` / `⌘W` / 双击立即无痕销毁 |
| **隐私插件（扩展）** | `plugin.smartRedact`（敏感信息一键智能打码） | 可选开启 | 关闭后隐藏脱敏按钮；开启时利用本地 `Vision` + 正则自动定位 Key/邮箱/手机号/IP 并生成可二次编辑的马赛克图元，并通过高于遮罩层级（`screenSaver + 1`）且**锚定在当前截图选区内部居中显示**的轻提示浮窗实时反馈扫描进度、命中数量或「未在选区内识别到敏感信息」 |
| **调试插件（扩展）** | `plugin.inspector`（像素放大镜吸色与智能测距尺） | 可选开启 | 关闭后不渲染光标网格放大镜与边缘测距线；开启时支持像素级 `HEX` 吸色与元素间距自动测量 |
| **美化插件（扩展）** | `plugin.backdrop`（窗口智能磁吸抠图与渐变衬底） | 可选开启 | 关闭后仅纯手动拉框输出；开启时支持光标自动识别独立窗口（可选去阴影）并一键套上圆角阴影渐变背景板 |
| **工作流插件（扩展）** | `plugin.workbench`（独立工作台与 Combi Mode 拼图） | **默认开启** | 关闭后隐藏菜单栏工作台入口并清空内存工作台；开启后自动暂存每次区域截屏与长截屏，顶栏采用统一 `28×28` 纯图标风格（清空、截屏自动隐藏眼睛按钮、Combi Mode 切换，均带即时悬停说明），支持独立缩放窗口内缩略图拖拽排序、放大编辑（禁用二次拖动/长截屏/贴图/衬底，支持悬停多格式另存）与工作台内 Switch 控制的 Combi Mode（自由边沿磁吸动画 / `2×2`、`2×3`、`3×2`、`3×3` 网格模板拼图，Combi 下单击缩略图支持无工具栏放大预览） |
| **结构提取（扩展）** | `plugin.tableExtract`（表格截图直转 Excel / Markdown） | 可选开启 | 关闭后隐藏 `[⊞ 提表格]`；开启时基于 `Vision` 文档结构解析行列并执行严格多行多列结构校验（拒绝普通单列段落/散落文本误判），同时输出 HTML / TSV 与 Markdown 表格至剪贴板；若当前选区不支持或未识别到有效表格，在选区内部直接弹出轻提示反馈 |
| **视觉分割（扩展）** | `plugin.subjectLift`（一键主体免抠透明贴纸） | 可选开启 | 关闭后隐藏 `[✂️ 抠主体]` 且不调用神经网络分割；开启时基于 `VNGenerateForegroundInstanceMaskRequest` 输出透明底 Alpha PNG 至剪贴板 |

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
1. **无感常驻与焦点无缝衔接**：`Info.plist` 设置 `LSUIElement = YES`，不驻留 Dock、不进 `⌘Tab` 列表；唤起冻结遮罩时在当前桌面空间激活 `.accessory` 应用上下文（不切换全屏 Space）以保证 macOS WindowServer 实时响应自定义工具光标与键鼠事件，退出截屏或进入长截屏穿透滚动时自动将焦点归还给原前置应用。
2. **热键响应与画面冻结**：
   - 使用 Carbon `RegisterEventHotKey` + `InstallEventHandler` 绑定到 `GetEventDispatcherTarget()` 注册全局热键（免辅助功能权限）；仅在使用默认 `⌘A` 且设置中心/长图编辑器获焦，或正在文字标注输入/录制快捷键时临时挂起，并在应用失焦（`didResignActiveNotification`）自动清理窗口焦态挂起、系统唤醒（`didWakeNotification`）自动重注册，杜绝热键卡死失效。设置中心与菜单栏同步展示实时热键注册状态。
   - 按下瞬间并发调用 `SCScreenshotManager.captureImage(contentFilter:configuration:)` 抓取所有在线 `NSScreen` 的原生 Retina 静态帧（保留原显示器 `CGColorSpace`），任何非权限异常亦通过轻提示浮窗明确告知，绝不静默失败。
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
| 屏幕悬浮贴图 | `pin` | 钉在桌面最顶层 |
| 智能隐私脱敏 | `eye.trianglebadge.exclamationmark` | 敏感信息自动遮蔽 |
| 像素放大镜吸色 | `eyedropper.halffull` | 像素级取色与标尺检测 |
| 窗口磁吸与衬底 | `macwindow` | 独立窗口识别与套壳美化 |
| 撤销 / 重做 / 取消 / 确定 / 设置 | `arrow.uturn.backward` / `arrow.uturn.forward` / `xmark` / `checkmark` / `gearshape` | 标准系统通用操作符号 |

工具栏（`FloatingToolbarView`）基于 `FeatureRegistry` 动态计算可见区块，**始终采用主流审美单行毛玻璃胶囊布局**，按 `标注与样式 | 采集与智能 | 输出确认` 三段组织，全局所有操作图标严格统一为 **`28×28pt`（`13.5pt` SF Symbol）纯图标态、悬停即时展示功能名称与简介**（`UniformIconButton` + `FloatingHoverTooltipManager`）：

- **常规核心模块开启态（单行三段式）**：
  ```text
  ┌───────────────────────────────────────────────────────────────────────────────────┐
  │ [□] [↗] [🖍] [T] [▦] [●样式/RGB/12-32px] │ [长截屏] │ [↶] [↷] [↓PNG/JPG/JPEG] [✕] [✓] │
  └───────────────────────────────────────────────────────────────────────────────────┘
  ```
- **仅开启「矩形 + 箭头」（关闭调色板、长截屏及其他工具）**：
  ```text
  ┌──────────────────────────────────────────────────────────┐
  │ [rectangle] [arrow.up.right] │ [undo] [redo] [↓] [✕] [✓] │
  └──────────────────────────────────────────────────────────┘
  ```
- **全部可插拔模块关闭（极致纯净框选态）**：
  ```text
  ┌─────────────────────────┐
  │ [↓PNG/JPG/JPEG] [✕] [✓] │
  └─────────────────────────┘
  ```

- **全局统一图标规范、非裁切悬浮提示与多格式悬停导出（`ToolbarTooltipSupport`）**：
  - **统一图标规则（`AppIconButtonMetrics` + `UniformIconButton`）**：截屏工具栏、工作台顶栏/放大顶栏/拼图底栏、长截屏 HUD 及编辑器工具栏中的所有操作按钮均统一为 `28×28pt` 纯图标按钮，静态不堆叠文字，悬停通过全局 `FloatingHoverTooltipManager`（`screenSaver + 2` 穿透浮窗）零延迟展示标题与简介，绝不被滚动容器、Popovers 或窄小 HUD 裁切。
  - **悬停多格式另存（`HoverSaveFormatButton` + `HoverSaveFormatMenuManager`）**：鼠标悬停在保存图标上即时弹出 `[另存为 PNG | JPG | JPEG]` 交互浮窗，点击任意格式直接通过 `NSSavePanel` 导出（JPG/JPEG 自动以白色底合成透明通道），直接点击保存图标默认导出 PNG。
  - **无刻度连续滑块规范**：工具栏字号滑块（`12px–32px`）、RGB 三通道滑块与设置中心所有滑块均不传入 `step:` 参数，而是在 `Binding` 内执行四舍五入取整，彻底消除 macOS `NSSlider` 底部密集黑色刻度短线。
  - **克制轻提示浮窗（`FeedbackToastHUD`）**：层级 `screenSaver + 1`，采用圆润胶囊 `.regularMaterial` 样式；OCR 识别成功或二维码解析时的「查看全文 / 打开链接」按钮改为低饱和度无框 Accent 浅底胶囊 + 发丝分隔线，彻底替代非激活态发白的 `.borderedProminent` 按钮。
  - **键盘事件防递归崩溃修复与常驻防退出保护**：分离 `SelectionView.handleKeyDown(_:) -> Bool` 与 `SelectionView.keyDown(with:)`，并在 `SelectionOverlayWindow.keyDown(with:)` 中增加 `firstResponder !== selectionView` 与 `isForwardingKeyDown` 重入保护，彻底根治截屏期按下未绑定按键（如空格键）触发响应链无限递归导致 `EXC_BAD_ACCESS` 栈溢出闪退的 Bug；同时在 `AppDelegate` 中显式调用 `disableAutomaticTermination`、`disableSuddenTermination` 及 `applicationShouldTerminateAfterLastWindowClosed -> false` 确保菜单栏服务稳定常驻。

---

### 3.4 非破坏性矢量标注与二次编辑底座

所有标注对象统一建模为不可变值结构体 `struct AnnotationItem: Identifiable, Equatable, Sendable`，画布底层持有只读原图 `CGImage`，上层实时矢量化绘制图元列表：

| 模块 | 图元核心数据 | 创建与底座二次编辑能力 | 渲染与按需加载细节 |
| :--- | :--- | :--- | :--- |
| **矩形框** | `rect: CGRect`, `color`, `lineWidth` | 拖拽创建；点选边框平移，**8 个控制手柄**二次缩放宽高 | 2pt 微圆角抗锯齿矢量描边 |
| **箭头** | `start: CGPoint`, `end: CGPoint`, `color`, `scale` | 起点拖向终点；选中后拖拽**首尾 2 个控制点**转向/伸缩，拖箭身整体平移 | 流线型楔形箭身（细尾渐宽至箭簇） |
| **高亮** | `points: [CGPoint]` 或 `rect: CGRect`, `color` | 默认**自由涂抹，按住 `Shift` 锁定水平直线涂抹**（设置中心亦可切为矩形拉框）；画完可二次拖动/缩放/改色 | **`.multiply` 正片叠底混合模式**，底层黑字清晰锐利不发灰 |
| **文字描述** | `origin: CGPoint`, `text: String`, `fontSize`, `color` | **点击文字工具后自动在选区中央生成简洁白底原生输入框（`DraggableTextEditorBox`）**：纯白输入卡片配克制焦环阴影与右上角紧凑白底浮动图标胶囊（四向拖拽柄 / 确认 `✓` / 移除 `×`，100% SF Symbols），占位提示直接在 `NSTextView` 绘制层实现——输入任意字符或进入中文输入法预编辑态时立即自动消失；支持选区内拖拽定位、改色与即时删除；提交后支持单击拖动、双击重开编辑/移除、选中按 `⌫` 删除或拖角点缩放字号 | 原生 `CoreText`（`NSFont.systemFont`）矢量排版，支持多行与中英混排；白底编辑态使用白色字时自动附带细微投影保持清晰可读 |
| **马赛克** | `rect: CGRect`, `pixelScale: CGFloat` | 切换后选区内即时变为高对比 4×4 棋盘格准星光标，拉框打码；**画完后同样支持点选拖动打码框位置、缩放范围或删除** | **惰性非破坏实现**：仅在 `tool.mosaic` / `plugin.smartRedact` 实际存在马赛克图元时按像素粒度分桶生成 `CIPixellate` 缓存层（退出自动 `clearCaches()`），按图元区域 `clip` 蒙版裁切绘制 |
| **递增步骤序号** | `center: CGPoint`, `number: Int`, `color`, `radius` | 单击放置加大型 `32pt`（`radius = 16pt`）清晰递增圆章（落点按住即可微调）；**鼠标悬停在圆章主体时稳定显示拖拽手形（`.openHand` / `.closedHand`），迷你 `×` 关闭按钮分离放置在右上角外缘（`1.02 × radius`，附带窄桥过渡区零闪烁且仅交互期显示、绝不导出进成图），点击即可删除对应序号并自动重排剩余编号**，同时完整保留 `⌫` / `⌘Z` / `⇧⌘Z` 快捷键能力 | 原生 CoreGraphics 描边圆章 + 居中 `SF Pro Bold` 编号 |

- **调色联动**：选中任意已有图元或正在输入文字时点击调色板（若已启用），直接实时变更颜色并计入撤销栈。
- **窗口级快捷键转发与快照式撤销重做栈（`Undo / Redo`）**：每次鼠标释放、移动缩放完成、改字提交、改色或按 `⌫` 删除时，将轻量 `[AnnotationItem]` 数组压入快照栈；`SelectionOverlayWindow` 与 `LongImageEditorWindow` 均覆写 `performKeyEquivalent` 与 `keyDown`，确保点击工具栏按钮后无需二次点画布即可直接 `⌘Z` / `⇧⌘Z` / `⌫` / `⌘C`。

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

工程基于原生 `Swift Package Manager`（`Package.swift` 采用 `FurlrCore` 核心库 + `Furlr` 可执行入口 + `FurlrTests` Swift Testing 测试三目标分离，配套 `scripts/test.sh` 与 `scripts/package_app.sh` 一键编译打包签名脚本，兼容 CommandLineTools 与 Xcode）按核心底座与可插拔模块清晰分包：

```text
Furlr/
├── Package.swift
├── scripts/
│   ├── test.sh                             # Swift Testing 一键测试脚本（兼容 CLT 与 Xcode）
│   └── package_app.sh                      # Release Furlr.app 打包与自动签名脚本（优先使用本地证书，回退 ad-hoc）
├── Sources/
│   ├── FurlrAppEntry/
│   │   └── FurlrEntry.swift                # @main 可执行入口（调用 FurlrCore.FurlrAppLauncher）
│   └── Furlr/                              # FurlrCore 模块源码
│       ├── App/
│       │   ├── FurlrApp.swift              # App 启动器（NSApplication + .accessory 策略）
│       │   ├── AppDelegate.swift           # LSUIElement 菜单栏常驻、生命周期与全窗口回收
│       │   └── CaptureSessionCoordinator.swift # 截屏主状态机（会话代数防竞态、工具联动、插件分发）
│       ├── CoreSettings/
│       │   ├── PluggableFeature.swift      # 15 个可插拔模块声明式目录、SF Symbols 与快捷键定义
│       │   ├── FeatureRegistry.swift       # 模块开关、依赖联动、默认样式与衬底风格持久化
│       │   ├── LaunchAtLoginService.swift  # SMAppService.mainApp 开机自启状态与审批引导
│       │   └── SettingsCenterWindow.swift  # 设置中心（功能插拔+实时预览 / 热键录制与状态诊断 / 默认样式）
│       ├── Hotkey/
│       │   └── HotkeyManager.swift         # Carbon EventDispatcherTarget 全局热键、防卡死挂起与唤醒重注册
│       ├── Capture/
│       │   ├── ScreenSnapshotService.swift # [核心底座] ScreenCaptureKit 直连多屏静帧抓取与权限判断
│       │   ├── RegionStreamService.swift   # [长截屏插件] SCStream 30fps 选区帧流与取消防泄漏
│       │   └── ScrollStitcher.swift        # [长截屏插件] Vision 位移配准、去顶底栏、防回滚与轻量缩略图
│       ├── OverlayUI/
│       │   ├── SelectionGeometry.swift     # [核心底座] 8 控制点几何、屏幕边缘翻转避让纯计算模块
│       │   ├── SelectionOverlayWindow.swift # [核心底座] 全屏冻结遮罩、窗口级快捷键转发与穿透切换
│       │   ├── SelectionView.swift         # [核心底座] 选区拉框、8 控制点、磁吸高亮与吸色尺渲染
│       │   ├── FloatingToolbarView.swift   # [动态插拔] 按 FeatureRegistry 实时裁剪的悬浮工具栏
│       │   ├── ToolbarTooltipSupport.swift # [交互增强] .activeAlways 顶层工具栏悬浮提示气泡与定位几何
│       │   ├── ToolCursorFactory.swift     # [交互增强] 马赛克棋盘格/步骤序号/文字等工具感知 Retina 光标
│       │   ├── FeedbackToastHUD.swift      # [交互反馈] screenSaver+1 层级克制轻提示浮窗
│       │   ├── ScrollCaptureHUDView.swift  # [长截屏插件] 边缘翻转实时预览与 Esc/Return 控制浮窗
│       │   └── LongImageEditorWindow.swift # [长截屏插件] 超长图可滚动标注窗口（复用画布与工具栏）
│       ├── Annotation/
│       │   ├── AnnotationItem.swift        # 图元值模型与几何命中测试（框/箭头/高亮/字/马赛克/序号）
│       │   ├── AnnotationDocument.swift    # [核心底座] 选中拖拽/缩放状态、序号自动重排与快照撤销重做栈
│       │   ├── AnnotationCanvasView.swift  # [核心底座] 交互画布、序号直接拖拽与可拖拽/移除文本框
│       │   └── CompositeRenderer.swift     # Retina 离屏合成器（HDR 色彩空间回退 + 分粒度惰性马赛克缓存）
│       ├── Plugins/
│       │   ├── OCRBarcodePlugin.swift      # [M5] 离线 OCR（严格弱序阅读重排）与二维码直读
│       │   ├── PinOverlayPlugin.swift      # [M5] 右上角默认悬浮贴图（可拖动顶栏、滚轮透明度、Esc 取消）
│       │   ├── SmartRedactPlugin.swift     # [M5] Vision + NSDataDetector + Regex 敏感信息智能打码
│       │   ├── PixelInspectorPlugin.swift  # [M5] 内存像素 HEX 吸色、边缘精确放大镜与四向测距尺
│       │   ├── BackdropPlugin.swift        # [M5] 窗口磁吸无阴影抠图与 4 套克制原生圆角阴影衬底
│       │   ├── Workbench/                  # [工作台插件] 独立工作台窗口、放大标注编辑器与 Combi Mode 拼图引擎
│       │   │   ├── WorkbenchModel.swift
│       │   │   ├── WorkbenchCombiEngine.swift
│       │   │   ├── WorkbenchEnlargedEditorView.swift
│       │   │   ├── WorkbenchView.swift
│       │   │   └── WorkbenchWindowController.swift
│       │   ├── TableExtractPlugin.swift    # [M6] macOS 26+ RecognizeDocumentsRequest 表格还原(HTML/TSV/MD)与非表格拦截
│       │   └── SubjectLiftPlugin.swift     # [M6] 前景实例分割与透明通道边缘紧致裁切
│       ├── Output/
│       │   ├── ClipboardWriter.swift       # [核心底座] NSPasteboard 图像/文本/多格式表格无痕写入
│       │   └── ClipboardImageReader.swift  # [核心底座] NSPasteboard 位图/访达图片文件无损读取（EXIF/Retina DPI）
│       └── Resources/
│           └── Info.plist                  # LSUIElement = YES & 录屏权限描述
└── Tests/FurlrTests/
    ├── FeatureRegistryTests.swift          # 插件开关联动、快捷键释放与状态自愈测试
    ├── SelectionGeometryTests.swift        # 8 控制点微调、工具栏避让与 Retina 裁切测试
    ├── AnnotationDocumentTests.swift       # 5 类标注、二次编辑、序号重排与惰性马赛克测试
    ├── ScrollStitcherTests.swift           # 纵向位移拼接、顶底栏去重、防回滚与 HUD 避让测试
    ├── MemoryStressTests.swift             # 零循环引用与 30 轮高分压测内存回落验证
    ├── ExtensionPluginsTests.swift         # M5 离线 OCR/QR、智能脱敏、吸色测距、衬底与贴图测试
    ├── AIVisionTranslateTests.swift        # M6 表格结构提取、非表格拒绝校验与透明通道抠图裁切测试
    ├── WorkbenchTests.swift                # 工作台生命周期、Combi Mode 布局校验、磁吸几何与宫格拼接测试
    ├── ClipboardImageTests.swift           # 剪贴板图片读取、直接标注/贴图、贴图转标注与多热键测试
    └── AuditRegressionTests.swift          # 审计回归、热键生命周期恢复、悬停提示、光标、白底文本框与贴图钳制测试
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
| **M6：高阶原生 AI 视觉插件包** | 按可插拔规范接入：`plugin.tableExtract`（表格结构还原 HTML/TSV/Markdown，非表格选区智能提示）、`plugin.subjectLift`（一键前景主体免抠透明 PNG） | 表格粘贴进 Excel/Notion 行列精准还原、非表格范围清晰提示不支持，抠图自带平滑透明通道且零第三方 API 依赖 |

---

## 6. 系统原生 API 可行性核验清单（已在 macOS 27.0.1 SDK 编译验证）

文档内规划的**全部核心底座与可插拔扩展模块均 100% 基于 macOS 原生公开框架实现**，零第三方 SDK、零私有 API（Private API）、零外部命令行工具依赖：

| 功能模块 | 所属原生框架 | 关键原生类型 / 接口签名 | 原生边界说明与工程处理 |
| :--- | :--- | :--- | :--- |
| 菜单栏常驻与开机自启 | `AppKit`, `ServiceManagement` | `NSStatusBar.system`, `SMAppService.mainApp` | `LSUIElement = YES` 原生隐藏 Dock 图标 |
| 全局热键（默认 `⌘A`） | `Carbon.HIToolbox` | `RegisterEventHotKey`, `InstallEventHandler(GetEventDispatcherTarget())` | 免辅助功能权限；使用 `GetEventDispatcherTarget()` 与失焦/休眠唤醒自愈机制防止热键失效；仅在文字输入、热键录制或使用默认 `⌘A` 且设置/编辑器获焦时临时挂起 |
| 多屏静帧抓取 & 窗口磁吸无阴影抠图 | `ScreenCaptureKit`, `CoreGraphics` | `SCScreenshotManager.captureImage`, `SCShareableContent`, `SCStreamConfiguration.ignoreShadowsSingleWindow` | 直接通过 `SCShareableContent` 校验录屏权限避免旧版预检误报；原生支持单窗口无阴影独立截取与多显示器原始色彩空间保留（打包脚本支持自动复用本地代码签名证书以保持 macOS TCC 权限稳定） |
| 手动长截屏穿透与拼接 | `AppKit`, `ScreenCaptureKit`, `Vision` | `NSWindow.ignoresMouseEvents`, `SCStream`, `VNTranslationalImageRegistrationRequest(targetedCIImage:)` | 原生鼠标滚轮穿透，Apple Silicon 硬件加速计算帧间位移 |
| 矢量标注、正片叠底高亮与惰性马赛克 | `CoreGraphics`, `CoreText`, `CoreImage` | `CGContext`, `CGBlendMode.multiply`, `NSTextView`, `CIFilter.pixellate()` | 纯内存矢量合成，马赛克仅在模块开启且首次绘制时惰性生成滤镜层 |
| 离线 OCR 与二维码直读 | `Vision` | `VNRecognizeTextRequest` (`.accurate`), `VNDetectBarcodesRequest` | 原生支持中英混排离线高精度识别（含任意扫描版/加密 PDF 屏幕画面） |
| 敏感信息智能打码 | `Vision`, `Foundation` | `VNRecognizeTextRequest` + `NSDataDetector` + Swift `Regex` | 原生定位手机号/邮箱/链接/Key 的字符级包围盒并转为可编辑马赛克图元 |
| 像素放大镜吸色与测距尺 | `CoreGraphics`, `AppKit` | `CGImage` 内存 `CGDataProvider` 像素直读 | 直接从已定格的 Retina 内存帧采样像素色值与边缘距离，零额外系统调用 |
| 屏幕悬浮贴图对比 | `AppKit` | `NSPanel` (`.floating` 层级, `alphaValue` 透明度控制, `NSVisualEffectView` 可拖动顶栏, 实时屏幕边界钳制) | 默认贴靠当前屏幕右上角并自动级联避让，顶部抓手栏直观提示可拖动/滚轮调透明/Esc 取消；拖动时实时钳制 X/Y 边界最多截断自身宽高一半，获焦后按 `Esc` 即刻释放内存 |
| 表格截图转 Excel/Markdown | `Vision` | `RecognizeDocumentsRequest`, `DocumentObservation.Container.Table` | macOS 26+ 原生表格结构化识别 + 多行多列/填充率校验回退；非表格或过小选区在选区内居中提示不支持 |
| 一键主体免抠透明贴纸 | `Vision`, `CoreImage` | `VNGenerateForegroundInstanceMaskRequest`, `CIFilter.blendWithMask()` | ANE 神经网络前景实例掩码分割，合成透明通道 PNG 直进剪贴板 |
| 系统剪贴板与多格式无痕导出 | `AppKit`, `ImageIO`, `UniformTypeIdentifiers` | `NSPasteboard.general`, `CGImageSource`, `NSBitmapImageRep` (`.png` / `.jpeg`) | 剪贴板写入 Retina PNG 数据与点尺寸，支持反向无损读取剪贴板位图与访达复制的图片文件（含 EXIF 方向校正与 DPI 识别）；显式另存支持 PNG / JPG / JPEG |

---

## 7. 近期重大迭代与 Bug 修复变更记录（2026-12）

1. **工作台默认开启**：`PluggableFeature.workbench` 默认启用（`isDefaultEnabled == true`），设置中心可按需关闭。
2. **工具栏实时字号滑块（12px–32px）与去除刻度黑线**：样式弹窗字号与设置中心所有滑块改用无 `step:` 连续滑块并在 Binding 内取整，彻底消除 macOS `NSSlider` 底部黑色短线刻度。
3. **工具栏单行三段式重构与统一 RGB 样式弹窗**：移除双行折行割裂布局，合并 5 个内联色点与线宽按钮为单一 `28×28` 当前色块入口；弹窗内置 8 色精选预设（全色点即时悬停提示）、**系统 ColorPicker + R/G/B 连续滑块自由取色**、线条粗细与 `12–32px` 字号滑块；设置中心同步接入自由 RGB 取色器。
4. **移除指针工具按钮，升级悬停 1 秒拖拽选区与标注后锁定**：从工具栏移除指针按钮（再次点击当前画笔可退出标注态）；未标注前支持 8 控制点即时缩放以及**鼠标悬停选区内 1 秒解锁拖拽重定位**（附轻提示与手形光标）；一旦选区内存在任何标注即立即锁定选区位置与尺寸防止错位，同时保留点击已有标注二次编辑/删除能力。
5. **全局统一 `28×28pt` 纯图标按钮与非裁切即时悬浮提示规范**：新建 `AppIconButtonMetrics`、`UniformIconButton` 与 `FloatingHoverTooltipManager`（`screenSaver + 2` 穿透浮窗），统一覆盖截屏工具栏（含最右侧确认/取消按钮）、工作台顶栏（清空 + 保留并统一样式的「截屏时自动隐藏工作台」眼睛按钮 + Combi 切换）/放大顶栏/拼图底栏、长截屏 HUD 及编辑器工具栏。
6. **长截屏 HUD 与长图标注确认合并同步存入工作台**：移除长截屏 HUD 与长图编辑器的独立「添加到工作台」按钮，改为确认复制剪贴板时若工作台开启则自动同步存入工作台，HUD 精简为 3 枚等大 `28×28` 图标按钮（取消 / 去标注 / 确定）。
7. **悬停多格式另存为（PNG / JPG / JPEG）**：新建 `HoverSaveFormatButton` 与 `HoverSaveFormatMenuManager`，悬停保存图标即刻展示 `PNG | JPG | JPEG` 选项（点击图标默认 PNG），并同步拓展至工作台右键菜单与悬浮贴图右键菜单。
8. **OCR 识别成功轻提示 UI 升级**：将 `FeedbackToastHUD` 升级为圆润胶囊样式，以发丝分隔线 + 低饱和度无框 Accent 浅底按钮替代非激活窗下发白突兀的 `.borderedProminent` 按钮。
9. **根治概率性非人为关闭/闪退 Bug**：通过排查 macOS 崩溃日志（`Furlr-*.ips`）定位到 `SelectionOverlayWindow.keyDown(with:)` 与 `SelectionView.keyDown(with:)` 在按下未绑定快捷键时产生响应链无限递归导致 `EXC_BAD_ACCESS` 栈溢出；分离 `SelectionView.handleKeyDown(_:) -> Bool` 并加入 `firstResponder !== selectionView` 与 `isForwardingKeyDown` 重入锁，同时在 `AppDelegate` 中禁用系统自动/突发终止与关窗退出策略，彻底消除闪退与异常退出。
10. **剪贴板图片直接进标注 / 悬浮贴图**：新增 `ClipboardImageReader` 无损读取剪贴板位图与访达图片文件（自动校正 EXIF 旋转与 Retina DPI，忽略非图片文件图标）；升级 `LongImageEditorWindow` 支持剪贴板/贴图居中自适应缩放、`⌘±`/`⌘0` 缩放、渐变衬底与 `⇧⌘P` 转悬浮贴图；在菜单栏、设置中心（可选全局热键）、悬浮贴图（`⌘E`/右键转标注）与工作台（`⌘V` 粘贴、卡片右键悬浮贴图）全链路打通。
