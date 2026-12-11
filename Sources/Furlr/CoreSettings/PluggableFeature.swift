import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Logical grouping of pluggable modules displayed in the Settings Center.
public enum FeatureGroup: String, CaseIterable, Identifiable, Sendable {
    case annotation
    case style
    case capture
    case extended
    case aiExtended

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .annotation: return "标注工具"
        case .style: return "样式控件"
        case .capture: return "高级采集"
        case .extended: return "原生亮点扩展"
        case .aiExtended: return "高阶原生 AI 视觉"
        }
    }

    public var subtitle: String {
        switch self {
        case .annotation: return "关闭后从工具栏移除并释放对应快捷键与底层资源"
        case .style: return "关闭后直接使用「默认样式」配置，工具栏自动收窄"
        case .capture: return "关闭后不初始化屏幕视频流与长图拼接管线"
        case .extended: return "纯本地原生框架实现，按需启用零额外内存开销"
        case .aiExtended: return "基于 macOS 原生 Vision 能力，完全离线免 API Key"
        }
    }
}

/// Declarative catalog of all pluggable modules in Furlr.
public enum PluggableFeature: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    // Core default-enabled annotation plugins
    case rectangle = "tool.rectangle"
    case ellipse = "tool.ellipse"
    case arrow = "tool.arrow"
    case freehand = "tool.freehand"
    case highlight = "tool.highlight"
    case text = "tool.text"
    case mosaic = "tool.mosaic"

    // Core default-enabled style & capture plugins
    case palette = "ui.palette"
    case scrollCapture = "capture.scroll"

    // Extended plugins (optional, off by default)
    case counter = "tool.counter"
    case spotlight = "tool.spotlight"
    case loupe = "tool.loupe"
    case ocr = "plugin.ocr"
    case pin = "plugin.pin"
    case livePin = "plugin.livePin"
    case smartRedact = "plugin.smartRedact"
    case inspector = "plugin.inspector"
    case backdrop = "plugin.backdrop"
    case watermark = "plugin.watermark"
    case workbench = "plugin.workbench"

    // High-order AI vision plugins (optional, off by default)
    case tableExtract = "plugin.tableExtract"
    case subjectLift = "plugin.subjectLift"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .rectangle: return "矩形框"
        case .ellipse: return "椭圆 / 圆形"
        case .arrow: return "箭头"
        case .freehand: return "自由画笔"
        case .highlight: return "高亮"
        case .text: return "文字描述"
        case .mosaic: return "马赛克"
        case .palette: return "调色板与线宽"
        case .scrollCapture: return "手动纵向长截屏"
        case .counter: return "递增步骤序号"
        case .spotlight: return "聚光灯压暗"
        case .loupe: return "局部放大镜"
        case .ocr: return "离线 OCR 与二维码"
        case .pin: return "屏幕悬浮贴图"
        case .livePin: return "实时画面悬浮窗"
        case .smartRedact: return "敏感信息智能打码"
        case .inspector: return "像素放大镜与测距尺"
        case .backdrop: return "窗口磁吸与渐变衬底"
        case .watermark: return "克制水印与时间戳"
        case .workbench: return "工作台"
        case .tableExtract: return "表格截图转 Excel / Markdown"
        case .subjectLift: return "一键主体免抠透明贴纸"
        }
    }

    public var detailDescription: String {
        switch self {
        case .rectangle: return "绘制 2pt 微圆角矩形选框，支持二次拖拽与 8 控制点缩放"
        case .ellipse: return "绘制抗锯齿椭圆/圆形选框（按住 Shift 锁定正圆），支持二次缩放"
        case .arrow: return "流线型楔形指向箭头，支持首尾控制点转向与整体平移"
        case .freehand: return "顺滑自由手绘标注笔触，支持二次平移与缩放改色"
        case .highlight: return "正片叠底荧光笔涂抹（按住 Shift 锁水平直线），文字锐利不发灰"
        case .text: return "简洁白底内联文本框，支持纯净/胶囊底衬/气泡标签与多行中英混排"
        case .mosaic: return "惰性非破坏马赛克，支持拉框打码与单击文字行精准吸附打码"
        case .palette: return "在悬浮工具栏显示色块与粗细切换器；无着色标注时自动隐藏"
        case .scrollCapture: return "鼠标穿透原生滚动 + Vision 位移配准自动去顶底栏拼接长图"
        case .counter: return "单击依次放置 ①②③ 序号圆章，悬停可拖动或点击右上角关闭并自动重排"
        case .spotlight: return "框选 1 个或多个高亮焦点区域，自动柔和压暗其余背景突出重点"
        case .loupe: return "拖出 2× 局部放大镜，支持拖拽放大视口分离连线突出细节"
        case .ocr: return "本地 Vision 毫秒级提字或直读屏幕二维码并写入剪贴板"
        case .pin: return "将选区/标注结果置顶悬浮于桌面，支持滚轮调节透明度对比"
        case .livePin: return "将屏幕局部区域以低功耗实时画面置顶悬浮（盯终端/进度/行情）"
        case .smartRedact: return "自动识别手机号、邮箱、IP、密钥与人脸头像并生成可编辑马赛克"
        case .inspector: return "光标像素级放大镜 HEX 吸色与相邻边缘智能像素测距"
        case .backdrop: return "自动磁吸识别独立窗口（可选去阴影）并一键套用圆角阴影衬底"
        case .watermark: return "输出时在边角或斜向平铺叠加克制半透明水印与时间戳标签"
        case .workbench: return "独立窗口自动暂存截屏，支持放大标注、拼图与多图一键导出 PDF"
        case .tableExtract: return "利用 Vision 文档结构解析行列，同时输出 TSV 与 Markdown 表格"
        case .subjectLift: return "基于神经网络前景实例分割，一键输出透明背景 Alpha PNG"
        }
    }

    /// 100% macOS built-in SF Symbol name (verified on macOS 26/27 SDK).
    public var symbolName: String {
        switch self {
        case .rectangle: return "rectangle"
        case .ellipse: return "circle"
        case .arrow: return "arrow.up.right"
        case .freehand: return "scribble.variable"
        case .highlight: return "highlighter"
        case .text: return "character.textbox"
        case .mosaic: return "checkerboard.rectangle"
        case .palette: return "paintpalette"
        case .scrollCapture: return "arrow.up.and.down.text.horizontal"
        case .counter: return "1.circle"
        case .spotlight: return "flashlight.on.fill"
        case .loupe: return "plus.magnifyingglass"
        case .ocr: return "text.viewfinder"
        case .pin: return "pin"
        case .livePin: return "pip"
        case .smartRedact: return "eye.trianglebadge.exclamationmark"
        case .inspector: return "eyedropper.halffull"
        case .backdrop: return "macwindow"
        case .watermark: return "seal"
        case .workbench: return "square.grid.2x2"
        case .tableExtract: return "tablecells"
        case .subjectLift: return "sparkles.rectangle.stack"
        }
    }

    /// Single-key lowercase shortcut active ONLY when the feature is enabled.
    public var shortcutKey: String? {
        switch self {
        case .rectangle: return "r"
        case .ellipse: return "v"
        case .arrow: return "a"
        case .freehand: return "f"
        case .highlight: return "h"
        case .text: return "t"
        case .mosaic: return "m"
        case .palette: return nil
        case .scrollCapture: return "s"
        case .counter: return "n"
        case .spotlight: return "g"
        case .loupe: return "u"
        case .ocr: return "o"
        case .pin: return "p"
        case .livePin: return "k"
        case .smartRedact: return "d"
        case .inspector: return "i"
        case .backdrop: return "b"
        case .watermark: return "w"
        case .workbench: return nil
        case .tableExtract: return "e"
        case .subjectLift: return "l"
        }
    }

    public var group: FeatureGroup {
        switch self {
        case .rectangle, .ellipse, .arrow, .freehand, .highlight, .text, .mosaic:
            return .annotation
        case .palette:
            return .style
        case .scrollCapture:
            return .capture
        case .counter, .spotlight, .loupe, .ocr, .pin, .livePin, .smartRedact, .inspector, .backdrop, .watermark, .workbench:
            return .extended
        case .tableExtract, .subjectLift:
            return .aiExtended
        }
    }

    /// Whether this feature belongs to the default-on core pluggable set.
    public var isDefaultEnabled: Bool {
        switch self {
        case .rectangle, .arrow, .highlight, .text, .mosaic, .palette, .scrollCapture, .workbench:
            return true
        case .ellipse, .freehand, .counter, .spotlight, .loupe, .ocr, .pin, .livePin,
             .smartRedact, .inspector, .backdrop, .watermark, .tableExtract, .subjectLift:
            return false
        }
    }

    /// Whether this feature acts as an interactive canvas drawing/annotation tool.
    public var isAnnotationTool: Bool {
        switch self {
        case .rectangle, .ellipse, .arrow, .freehand, .highlight, .text, .mosaic, .counter, .spotlight, .loupe:
            return true
        default:
            return false
        }
    }

    /// Whether this feature uses the color/stroke palette.
    public var usesColorStyle: Bool {
        switch self {
        case .rectangle, .ellipse, .arrow, .freehand, .highlight, .text, .counter, .loupe:
            return true
        default:
            return false
        }
    }

    /// Whether this feature renders as an action/workflow plugin button in the floating toolbar.
    public var isToolbarActionPlugin: Bool {
        switch self {
        case .ocr, .pin, .livePin, .smartRedact, .inspector, .backdrop, .watermark, .tableExtract, .subjectLift:
            return true
        default:
            return false
        }
    }

    public static var defaultEnabledSet: Set<PluggableFeature> {
        Set(allCases.filter(\.isDefaultEnabled))
    }

    public static func features(in group: FeatureGroup) -> [PluggableFeature] {
        allCases.filter { $0.group == group }
    }
}

/// Active interaction tool in the capture canvas.
public enum ActiveTool: Equatable, Hashable, Sendable {
    /// Core baseline tool: select, move, resize selection or existing annotation items.
    case pointer
    /// Any enabled pluggable drawing or interactive tool.
    case feature(PluggableFeature)

    public var symbolName: String {
        switch self {
        case .pointer: return "cursorarrow"
        case .feature(let feature): return feature.symbolName
        }
    }

    public var title: String {
        switch self {
        case .pointer: return "指针选择"
        case .feature(let feature): return feature.title
        }
    }
}

/// Highlight brush rendering style configurable in Settings Center.
public enum HighlightMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case freehand
    case rectangle

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .freehand: return "荧光笔自由涂抹（按住 Shift 锁定水平直线）"
        case .rectangle: return "矩形半透明色块"
        }
    }
}

/// Mosaic/redaction rendering style configurable in Settings Center.
public enum MosaicStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    case pixellate
    case blur

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .pixellate: return "像素马赛克"
        case .blur: return "高斯模糊"
        }
    }
}

/// Text annotation presentation style: clean plain glyphs, high-contrast rounded pill, or pointer callout bubble.
public enum TextAnnotationStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    case plain
    case pill
    case callout

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .plain: return "纯净文字"
        case .pill: return "胶囊底衬"
        case .callout: return "气泡标签"
        }
    }

    public var shortTitle: String {
        switch self {
        case .plain: return "纯净"
        case .pill: return "胶囊"
        case .callout: return "气泡"
        }
    }
}

/// Placement mode for restrained watermark / timestamp output (`plugin.watermark`).
public enum WatermarkPosition: String, CaseIterable, Codable, Identifiable, Sendable {
    case bottomRight
    case bottomLeft
    case topRight
    case topLeft
    case tiledDiagonal

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .bottomRight: return "右下角"
        case .bottomLeft: return "左下角"
        case .topRight: return "右上角"
        case .topLeft: return "左上角"
        case .tiledDiagonal: return "斜向平铺"
        }
    }
}

/// Tear seam visual style for Long Image Fold/Tear-Out cuts.
public enum TearEdgeStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    case zigzag
    case wave

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .zigzag: return "锯齿撕裂线"
        case .wave: return "波浪省略线"
        }
    }
}

/// Stroke width tier for vector annotations.
public enum StrokeWidthPreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case thin
    case medium
    case thick

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .thin: return "细"
        case .medium: return "中"
        case .thick: return "粗"
        }
    }

    public var lineWidth: CGFloat {
        switch self {
        case .thin: return 2.0
        case .medium: return 4.0
        case .thick: return 6.0
        }
    }
}

/// Curated restrained native annotation color presets.
public struct AnnotationColorPreset: Equatable, Hashable, Codable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let red: Double
    public let green: Double
    public let blue: Double

    public init(id: String, name: String, red: Double, green: Double, blue: Double) {
        self.id = id
        self.name = name
        self.red = red
        self.green = green
        self.blue = blue
    }

    public var cgColor: CGColor {
        CGColor(srgbRed: red, green: green, blue: blue, alpha: 1.0)
    }

    public var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: 1.0)
    }

    public var swiftUIColor: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: 1.0)
    }

    public var rgbComponents: (r: Int, g: Int, b: Int) {
        (
            r: min(255, max(0, Int((red * 255.0).rounded()))),
            g: min(255, max(0, Int((green * 255.0).rounded()))),
            b: min(255, max(0, Int((blue * 255.0).rounded())))
        )
    }

    public var hexString: String {
        let c = rgbComponents
        return String(format: "#%02X%02X%02X", c.r, c.g, c.b)
    }

    /// Creates a custom arbitrary RGB annotation color (used by RGB sliders and native ColorPicker).
    public static func custom(red: Double, green: Double, blue: Double) -> AnnotationColorPreset {
        let r = min(1.0, max(0.0, red))
        let g = min(1.0, max(0.0, green))
        let b = min(1.0, max(0.0, blue))
        let hex = String(
            format: "#%02X%02X%02X",
            Int((r * 255.0).rounded()),
            Int((g * 255.0).rounded()),
            Int((b * 255.0).rounded())
        )
        return AnnotationColorPreset(id: "custom.\(hex)", name: hex, red: r, green: g, blue: b)
    }

    public static func from(nsColor: NSColor) -> AnnotationColorPreset {
        let srgb = nsColor.usingColorSpace(.sRGB) ?? nsColor
        return custom(
            red: Double(srgb.redComponent),
            green: Double(srgb.greenComponent),
            blue: Double(srgb.blueComponent)
        )
    }

    public static let red = AnnotationColorPreset(id: "red", name: "红色", red: 1.0, green: 0.231, blue: 0.188)
    public static let orange = AnnotationColorPreset(id: "orange", name: "橙色", red: 1.0, green: 0.584, blue: 0.0)
    public static let yellow = AnnotationColorPreset(id: "yellow", name: "黄色", red: 1.0, green: 0.8, blue: 0.0)
    public static let green = AnnotationColorPreset(id: "green", name: "绿色", red: 0.204, green: 0.78, blue: 0.349)
    public static let blue = AnnotationColorPreset(id: "blue", name: "蓝色", red: 0.0, green: 0.478, blue: 1.0)
    public static let purple = AnnotationColorPreset(id: "purple", name: "紫色", red: 0.686, green: 0.322, blue: 0.871)
    public static let white = AnnotationColorPreset(id: "white", name: "白色", red: 1.0, green: 1.0, blue: 1.0)
    public static let charcoal = AnnotationColorPreset(id: "charcoal", name: "炭黑", red: 0.11, green: 0.11, blue: 0.118)

    public static let standardPalette: [AnnotationColorPreset] = [
        .red, .orange, .yellow, .green, .blue, .purple, .charcoal, .white
    ]
}

/// Global hotkey definition persisted in UserDefaults and registered via Carbon HIToolbox.
public struct HotkeySpec: Equatable, Hashable, Codable, Sendable {
    public var keyCode: UInt32
    public var carbonModifiers: UInt32

    public init(keyCode: UInt32, carbonModifiers: UInt32) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
    }

    /// Default shortcut: ⌃Z (Control + Z).
    public static let defaultCapture = HotkeySpec(
        keyCode: UInt32(kVK_ANSI_Z),
        carbonModifiers: UInt32(controlKey)
    )

    /// Legacy ⌘A shortcut spec (used to detect Select-All conflict when user explicitly picks ⌘A).
    public static let selectAllConflictSpec = HotkeySpec(
        keyCode: UInt32(kVK_ANSI_A),
        carbonModifiers: UInt32(cmdKey)
    )

    public var isValid: Bool {
        carbonModifiers != 0
    }

    /// True when the shortcut relies solely on Option (or Option+Shift) without Command or Control.
    public var isOptionOnly: Bool {
        let hasCmdOrCtrl = (carbonModifiers & UInt32(cmdKey | controlKey)) != 0
        let hasOption = (carbonModifiers & UInt32(optionKey)) != 0
        return hasOption && !hasCmdOrCtrl
    }

    public var displayString: String {
        var parts = ""
        if (carbonModifiers & UInt32(controlKey)) != 0 { parts += "⌃" }
        if (carbonModifiers & UInt32(optionKey)) != 0 { parts += "⌥" }
        if (carbonModifiers & UInt32(shiftKey)) != 0 { parts += "⇧" }
        if (carbonModifiers & UInt32(cmdKey)) != 0 { parts += "⌘" }
        parts += Self.keyName(for: keyCode)
        return parts
    }

    public static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var mask: UInt32 = 0
        if flags.contains(.command) { mask |= UInt32(cmdKey) }
        if flags.contains(.shift) { mask |= UInt32(shiftKey) }
        if flags.contains(.option) { mask |= UInt32(optionKey) }
        if flags.contains(.control) { mask |= UInt32(controlKey) }
        return mask
    }

    public static func keyName(for keyCode: UInt32) -> String {
        switch Int(keyCode) {
        case kVK_ANSI_A: return "A"
        case kVK_ANSI_B: return "B"
        case kVK_ANSI_C: return "C"
        case kVK_ANSI_D: return "D"
        case kVK_ANSI_E: return "E"
        case kVK_ANSI_F: return "F"
        case kVK_ANSI_G: return "G"
        case kVK_ANSI_H: return "H"
        case kVK_ANSI_I: return "I"
        case kVK_ANSI_J: return "J"
        case kVK_ANSI_K: return "K"
        case kVK_ANSI_L: return "L"
        case kVK_ANSI_M: return "M"
        case kVK_ANSI_N: return "N"
        case kVK_ANSI_O: return "O"
        case kVK_ANSI_P: return "P"
        case kVK_ANSI_Q: return "Q"
        case kVK_ANSI_R: return "R"
        case kVK_ANSI_S: return "S"
        case kVK_ANSI_T: return "T"
        case kVK_ANSI_U: return "U"
        case kVK_ANSI_V: return "V"
        case kVK_ANSI_W: return "W"
        case kVK_ANSI_X: return "X"
        case kVK_ANSI_Y: return "Y"
        case kVK_ANSI_Z: return "Z"
        case kVK_ANSI_0: return "0"
        case kVK_ANSI_1: return "1"
        case kVK_ANSI_2: return "2"
        case kVK_ANSI_3: return "3"
        case kVK_ANSI_4: return "4"
        case kVK_ANSI_5: return "5"
        case kVK_ANSI_6: return "6"
        case kVK_ANSI_7: return "7"
        case kVK_ANSI_8: return "8"
        case kVK_ANSI_9: return "9"
        case kVK_Space: return "Space"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        default: return "Key(\(keyCode))"
        }
    }
}
