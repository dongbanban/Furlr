import CoreGraphics
import Foundation
import Vision

/// Category of sensitive token automatically detected by `SmartRedactPlugin`.
public enum SensitiveMatchKind: String, Equatable, Sendable {
    case apiKeyOrSecret
    case email
    case phoneNumber
    case ipv4Address
    case ipv6Address
    case idCard
    case bankCard
    case secretAssignment
}

/// Character-range sensitive match inside a line of recognized text.
public struct SensitiveTextMatch: Equatable, Sendable {
    public let kind: SensitiveMatchKind
    public let matchedText: String
    public let range: Range<String.Index>
}

/// Native privacy redaction plugin (`plugin.smartRedact`).
/// Uses Vision OCR + NSDataDetector + Swift Regex to localize API keys, emails, phone numbers,
/// and IP addresses at character bounding-box precision and emits secondary-editable mosaic items.
public enum SmartRedactPlugin {
    /// Pure pattern scanner usable both by Vision OCR pipeline and unit tests.
    public static func detectSensitiveMatches(in text: String) -> [SensitiveTextMatch] {
        var matches: [SensitiveTextMatch] = []

        // 1. Secret tokens / API keys / Credentials / PII
        let regexRules: [(SensitiveMatchKind, String)] = [
            (.apiKeyOrSecret, #"\b(?:sk-[A-Za-z0-9_\-]{16,}|ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z\-_]{25,}|xox[baprs]-[0-9A-Za-z\-]{10,}|eyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,})\b"#),
            (.secretAssignment, #"(?i)\b(?:Bearer\s+[A-Za-z0-9\-._~+/]+=*|(?:password|passwd|pwd|secret|api[_-]?key|access[_-]?token|auth[_-]?token)\s*[:=]\s*[^\s,;'"`]{4,})"#),
            (.email, #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#),
            (.idCard, #"(?<!\d)[1-9]\d{5}(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])\d{3}[\dXx](?!\d)"#),
            (.bankCard, #"(?<!\d)(?:[3-6]\d{3}[\s\-]?\d{4}[\s\-]?\d{4}[\s\-]?\d{4}(?:[\s\-]?\d{1,3})?)(?!\d)"#),
            (.phoneNumber, #"(?<!\d)(?:\+?86[\s\-]?)?1[3-9]\d[\s\-]?\d{4}[\s\-]?\d{4}(?!\d)"#),
            (.ipv4Address, #"\b(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)\b"#),
            (.ipv6Address, #"(?<![0-9A-Fa-f:])(?:[0-9A-Fa-f]{1,4}:){2,7}[0-9A-Fa-f]{1,4}(?![0-9A-Fa-f:])"#)
        ]

        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        for (kind, pattern) in regexRules {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { continue }
            for hit in regex.matches(in: text, options: [], range: nsRange) {
                guard let swiftRange = Range(hit.range, in: text) else { continue }
                matches.append(SensitiveTextMatch(
                    kind: kind,
                    matchedText: String(text[swiftRange]),
                    range: swiftRange
                ))
            }
        }

        // 2. Native NSDataDetector for international phone numbers
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.phoneNumber.rawValue) {
            for hit in detector.matches(in: text, options: [], range: nsRange) {
                guard let swiftRange = Range(hit.range, in: text) else { continue }
                let snippet = String(text[swiftRange])
                // Avoid short numeric fragments that look like version numbers
                let digitCount = snippet.filter(\.isNumber).count
                guard digitCount >= 7 else { continue }
                if !matches.contains(where: { $0.range.overlaps(swiftRange) }) {
                    matches.append(SensitiveTextMatch(
                        kind: .phoneNumber,
                        matchedText: snippet,
                        range: swiftRange
                    ))
                }
            }
        }

        // Deduplicate overlapping matches deterministically (prefer longer match)
        let sorted = matches.sorted { lhs, rhs in
            if lhs.range.lowerBound != rhs.range.lowerBound {
                return lhs.range.lowerBound < rhs.range.lowerBound
            }
            return lhs.matchedText.count > rhs.matchedText.count
        }
        var deduplicated: [SensitiveTextMatch] = []
        for match in sorted {
            if let last = deduplicated.last, last.range.overlaps(match.range) {
                continue
            }
            deduplicated.append(match)
        }
        return deduplicated
    }

    /// Scans `croppedSelectionImage` via Vision OCR and returns editable `.mosaic` `AnnotationItem`s
    /// mapped directly into overlay `selectionRectInView` (AppKit bottom-left view points).
    public static func generateMosaicItems(
        in croppedSelectionImage: CGImage,
        selectionRectInView: CGRect,
        pixelScale: CGFloat
    ) async throws -> [AnnotationItem] {
        let sel = selectionRectInView.standardized
        return try await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
            request.usesLanguageCorrection = false // Keep exact token characters for regex accuracy

            let handler = VNImageRequestHandler(cgImage: croppedSelectionImage, options: [:])
            try handler.perform([request])

            var items: [AnnotationItem] = []
            for observation in request.results ?? [] {
                guard let candidate = observation.topCandidates(1).first else { continue }
                let text = candidate.string
                let sensitiveMatches = detectSensitiveMatches(in: text)
                guard !sensitiveMatches.isEmpty else { continue }

                for match in sensitiveMatches {
                    let normalizedBox: CGRect
                    if let subBox = try? candidate.boundingBox(for: match.range)?.boundingBox {
                        normalizedBox = subBox
                    } else {
                        normalizedBox = observation.boundingBox
                    }

                    // Vision normalized coordinates (origin bottom-left, 0...1) map directly to AppKit view space
                    let viewRect = CGRect(
                        x: sel.minX + normalizedBox.minX * sel.width,
                        y: sel.minY + normalizedBox.minY * sel.height,
                        width: normalizedBox.width * sel.width,
                        height: normalizedBox.height * sel.height
                    )
                    .insetBy(dx: -3, dy: -2)
                    .intersection(sel)

                    guard !viewRect.isNull, viewRect.width >= 4, viewRect.height >= 4 else { continue }
                    items.append(AnnotationItem(kind: .mosaic(rect: viewRect, pixelScale: pixelScale)))
                }
            }
            return items
        }.value
    }
}
