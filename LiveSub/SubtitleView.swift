import SwiftUI

/// 停駐區域與 PiP 浮窗共用的字幕視圖：
/// - 單一固定舒適比例，內容依實際寬度自適應字級、行數與留白（同時相容 PiP 手動捏合縮放）
/// - 支援「只顯示譯文」（預設，較大字級）與「原文＋譯文」即時切換
/// - 已定案譯文保持顯示，串流中的暫定譯文附加於後，長句自動縮小以完整顯示不截斷
struct SubtitleView: View {
    @ObservedObject var translator: Translator

    var body: some View {
        GeometryReader { proxy in
            let metrics = LayoutMetrics(
                size: proxy.size,
                displayMode: translator.displayMode
            )

            VStack(alignment: .leading, spacing: metrics.sectionSpacing) {
                if translator.displayMode == .originalAndTranslation && hasAnyOriginal {
                    combinedOriginalText
                        .font(.system(size: metrics.originalFontSize, weight: .regular))
                        .lineSpacing(metrics.originalLineSpacing)
                        .lineLimit(metrics.originalLineLimit)
                        .minimumScaleFactor(0.5)
                        .allowsTightening(true)
                        .multilineTextAlignment(.leading)
                        .layoutPriority(0)
                }

                combinedTranslationText
                    .font(.system(size: metrics.translationFontSize, weight: .semibold))
                    .lineSpacing(metrics.translationLineSpacing)
                    .lineLimit(metrics.translationLineLimit)
                    .minimumScaleFactor(0.45)
                    .allowsTightening(true)
                    .multilineTextAlignment(.leading)
                    .layoutPriority(1)
            }
            .padding(.horizontal, metrics.horizontalPadding)
            .padding(.vertical, metrics.verticalPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(Color.black.opacity(0.92))
            .accessibilityElement(children: .combine)
            .accessibilityLabel(accessibilitySummary)
        }
    }

    private var hasAnyOriginal: Bool {
        !translator.displayFinalizedOriginal.isEmpty || !translator.displayProvisionalOriginal.isEmpty
    }

    private var accessibilitySummary: String {
        if translator.latestTranslated.isEmpty {
            return "等待字幕"
        }
        return translator.latestTranslated
    }

    private var combinedOriginalText: Text {
        let finalized = translator.displayFinalizedOriginal
        let provisional = translator.displayProvisionalOriginal

        if finalized.isEmpty {
            return Text(verbatim: provisional)
                .foregroundStyle(Color.white.opacity(0.62))
        }
        if provisional.isEmpty {
            return Text(verbatim: finalized)
                .foregroundStyle(Color.white.opacity(0.68))
        }
        let finalizedSpan: Text = Text(verbatim: finalized).foregroundStyle(Color.white.opacity(0.68))
        let provisionalSpan: Text = Text(verbatim: provisional).foregroundStyle(Color.white.opacity(0.52))
        return Text("\(finalizedSpan) \(provisionalSpan)")
    }

    private var combinedTranslationText: Text {
        let finalized = translator.displayFinalizedTranslation
        let provisional = translator.displayProvisionalTranslation

        if finalized.isEmpty && provisional.isEmpty {
            return Text(verbatim: "等待字幕…")
                .foregroundStyle(Color.white.opacity(0.65))
        }
        if finalized.isEmpty {
            return Text(verbatim: provisional)
                .foregroundStyle(Color.white.opacity(0.92))
        }
        if provisional.isEmpty {
            return Text(verbatim: finalized)
                .foregroundStyle(Color.white)
        }
        let finalizedSpan: Text = Text(verbatim: finalized).foregroundStyle(Color.white)
        let provisionalSpan: Text = Text(verbatim: provisional).foregroundStyle(Color.white.opacity(0.78))
        return Text("\(finalizedSpan)\n\(provisionalSpan)")
    }
}

private struct LayoutMetrics {
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat
    let sectionSpacing: CGFloat
    let originalFontSize: CGFloat
    let translationFontSize: CGFloat
    let originalLineLimit: Int
    let translationLineLimit: Int
    let originalLineSpacing: CGFloat
    let translationLineSpacing: CGFloat

    init(size: CGSize, displayMode: SubtitleDisplayMode) {
        let width = max(size.width, 140)
        let height = max(size.height, 64)

        self.horizontalPadding = Self.clamp(width * 0.045, min: 10, max: 20)
        self.verticalPadding = Self.clamp(height * 0.085, min: 8, max: 16)

        switch displayMode {
        case .translationOnly:
            self.sectionSpacing = 0
            self.originalFontSize = 12
            self.originalLineLimit = 1
            self.originalLineSpacing = 2

            let widthDriven = Self.clamp(width * 0.066, min: 14, max: 25)
            let heightCap = Self.clamp(height * 0.22, min: 14, max: 25)
            self.translationFontSize = min(widthDriven, heightCap)
            self.translationLineLimit = width >= 300 ? 4 : 3
            self.translationLineSpacing = width >= 300 ? 4 : 3

        case .originalAndTranslation:
            self.sectionSpacing = Self.clamp(height * 0.045, min: 4, max: 8)

            let origWidthDriven = Self.clamp(width * 0.039, min: 10, max: 14)
            let origHeightCap = Self.clamp(height * 0.13, min: 10, max: 14)
            self.originalFontSize = min(origWidthDriven, origHeightCap)

            let transWidthDriven = Self.clamp(width * 0.056, min: 13, max: 21)
            let transHeightCap = Self.clamp(height * 0.185, min: 13, max: 21)
            self.translationFontSize = min(transWidthDriven, transHeightCap)

            self.originalLineLimit = width >= 280 ? 2 : 1
            self.translationLineLimit = width >= 280 ? 3 : 2
            self.originalLineSpacing = 2
            self.translationLineSpacing = 3
        }
    }

    private static func clamp(_ value: CGFloat, min minVal: CGFloat, max maxVal: CGFloat) -> CGFloat {
        Swift.min(Swift.max(value, minVal), maxVal)
    }
}
