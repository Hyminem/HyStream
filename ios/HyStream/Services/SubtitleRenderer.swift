import Foundation
import MediaAccessibility
import UIKit

struct SubtitleCue: Equatable {
    let startMs: Int
    let endMs: Int
    let text: String
}

/// Parses `.srt` and `.vtt` subtitle text into time-sorted cues.
enum SubtitleParser {
    static func parse(contentsOf url: URL) -> [SubtitleCue] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let raw: String
        if let utf8 = String(data: data, encoding: .utf8) {
            raw = utf8
        } else if let latin = String(data: data, encoding: .windowsCP1252) {
            raw = latin
        } else {
            return []
        }
        return parse(text: raw)
    }

    static func parse(text: String) -> [SubtitleCue] {
        let normalized = text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let blocks = normalized.components(separatedBy: "\n\n")
        var cues: [SubtitleCue] = []
        cues.reserveCapacity(blocks.count)

        for block in blocks {
            let lines = block
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }

            guard !lines.isEmpty else { continue }

            guard let timeLineIdx = lines.firstIndex(where: { $0.contains("-->") }) else {
                continue
            }

            let timeLine = lines[timeLineIdx]
            let parts = timeLine.components(separatedBy: "-->")
            guard parts.count >= 2,
                  let startMs = parseTimestampMs(parts[0]),
                  let endMs = parseTimestampMs(parts[1])
            else {
                continue
            }

            let textLines = lines[(timeLineIdx + 1)...]
            guard !textLines.isEmpty else { continue }

            let joined = textLines.joined(separator: "\n")
            let cleaned = stripFormattingTags(joined)
            if !cleaned.isEmpty {
                cues.append(SubtitleCue(startMs: startMs, endMs: endMs, text: cleaned))
            }
        }

        return cues.sorted { $0.startMs < $1.startMs }
    }

    static func activeText(in cues: [SubtitleCue], atMs timeMs: Int, delayMs: Int) -> String? {
        guard !cues.isEmpty else { return nil }
        let adjusted = timeMs - delayMs

        // Binary search for the last cue whose startMs <= adjusted
        var lo = 0
        var hi = cues.count - 1
        var candidate = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if cues[mid].startMs <= adjusted {
                candidate = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }

        guard candidate >= 0 else { return nil }
        // Check candidate and a couple preceding cues for overlapping dialogue lines
        let startCheck = max(0, candidate - 2)
        var matched: [String] = []
        for idx in startCheck...candidate {
            let cue = cues[idx]
            if adjusted >= cue.startMs && adjusted <= cue.endMs {
                matched.append(cue.text)
            }
        }
        return matched.isEmpty ? nil : matched.joined(separator: "\n")
    }

    private static func parseTimestampMs(_ raw: String) -> Int? {
        // Strip optional VTT cue settings after space (e.g. "00:01:02.500 align:start")
        let token = raw
            .trimmingCharacters(in: .whitespaces)
            .components(separatedBy: .whitespaces)
            .first ?? ""

        let normalized = token.replacingOccurrences(of: ",", with: ".")
        let colonParts = normalized.split(separator: ":")
        guard colonParts.count == 2 || colonParts.count == 3 else { return nil }

        let hours: Int
        let minutes: Int
        let secPart: String

        if colonParts.count == 3 {
            guard let h = Int(colonParts[0]), let m = Int(colonParts[1]) else { return nil }
            hours = h
            minutes = m
            secPart = String(colonParts[2])
        } else {
            guard let m = Int(colonParts[0]) else { return nil }
            hours = 0
            minutes = m
            secPart = String(colonParts[1])
        }

        let secPieces = secPart.split(separator: ".")
        guard let seconds = Int(secPieces[0]) else { return nil }
        let millis: Int
        if secPieces.count > 1 {
            let frac = String(secPieces[1].prefix(3)).padding(toLength: 3, withPad: "0", startingAt: 0)
            millis = Int(frac) ?? 0
        } else {
            millis = 0
        }

        return ((hours * 3600) + (minutes * 60) + seconds) * 1000 + millis
    }

    private static func stripFormattingTags(_ text: String) -> String {
        text
            .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\{\\[^}]+\}"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Reads the user's live iOS system caption appearance from
/// Settings -> Accessibility -> Subtitles & Captioning (`MediaAccessibility`).
struct SystemCaptionStyle {
    let font: UIFont
    let foregroundColor: UIColor
    let backgroundColor: UIColor
    let edgeStyle: MACaptionAppearanceTextEdgeStyle

    static func current() -> SystemCaptionStyle {
        let domain = MACaptionAppearanceDomain.user

        let scale = max(0.6, min(2.5, MACaptionAppearanceGetRelativeCharacterSize(domain, nil)))
        let fontSize = CGFloat(19.0) * scale

        let fontDesc = MACaptionAppearanceCopyFontDescriptorForStyle(domain, nil, .default).takeRetainedValue()
        let font = UIFont(descriptor: fontDesc as UIFontDescriptor, size: fontSize)

        let fgCG = MACaptionAppearanceCopyForegroundColor(domain, nil).takeRetainedValue()
        let fgAlpha = MACaptionAppearanceGetForegroundOpacity(domain, nil)
        let fgColor = UIColor(cgColor: fgCG).withAlphaComponent(fgAlpha > 0 ? fgAlpha : 1.0)

        let bgCG = MACaptionAppearanceCopyBackgroundColor(domain, nil).takeRetainedValue()
        let bgAlpha = MACaptionAppearanceGetBackgroundOpacity(domain, nil)
        let bgColor = UIColor(cgColor: bgCG).withAlphaComponent(bgAlpha)

        let edgeStyle = MACaptionAppearanceGetTextEdgeStyle(domain, nil)

        return SystemCaptionStyle(
            font: font,
            foregroundColor: fgColor,
            backgroundColor: bgColor,
            edgeStyle: edgeStyle
        )
    }

    func attributedString(for text: String) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineSpacing = 3

        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: foregroundColor,
            .paragraphStyle: paragraph
        ]

        switch edgeStyle {
        case .uniform:
            attrs[.strokeColor] = UIColor.black
            attrs[.strokeWidth] = -3.0
        case .dropShadow, .raised, .depressed:
            let shadow = NSShadow()
            shadow.shadowColor = UIColor.black.withAlphaComponent(0.9)
            shadow.shadowBlurRadius = 3.0
            shadow.shadowOffset = CGSize(width: 0, height: 1.5)
            attrs[.shadow] = shadow
        default:
            let shadow = NSShadow()
            shadow.shadowColor = UIColor.black.withAlphaComponent(0.75)
            shadow.shadowBlurRadius = 2.0
            shadow.shadowOffset = CGSize(width: 0, height: 1.0)
            attrs[.shadow] = shadow
        }

        return NSAttributedString(string: text, attributes: attrs)
    }
}
