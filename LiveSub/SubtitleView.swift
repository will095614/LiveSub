import SwiftUI

/// PiP 浮窗裡顯示的字幕：
/// - 依實際浮窗寬高與橫／直向形態自適應字級、行數與留白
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
            .background(Color.black.opacity(0.90))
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
        let width = max(size.width, 160)
        let height = max(size.height, 80)
        let aspect = width / height
        let isLandscapeBar = (aspect >= 2.2) || (width >= 420 && height <= 210)

        self.horizontalPadding = Self.clamp(width * 0.045, min: 12, max: 22)
        self.verticalPadding = Self.clamp(height * 0.08, min: 10, max: 18)

        switch displayMode {
        case .translationOnly:
            self.sectionSpacing = 0
            self.originalFontSize = 12
            self.originalLineLimit = 1
            self.originalLineSpacing = 2
            if isLandscapeBar {
                // 橫向寬扁字幕條：字級較大、行數精簡
                self.translationFontSize = Self.clamp(height * 0.25, min: 18, max: 28)
                self.translationLineLimit = height >= 135 ? 3 : 2
                self.translationLineSpacing = 3
            } else {
                // 直向較高卡片：舒適多行換行與充足字級
                self.translationFontSize = Self.clamp(width * 0.072, min: 17, max: 25)
                self.translationLineLimit = 5
                self.translationLineSpacing = 4
            }

        case .originalAndTranslation:
            if isLandscapeBar {
                self.sectionSpacing = 6
                self.originalFontSize = Self.clamp(height * 0.135, min: 11, max: 15)
                self.translationFontSize = Self.clamp(height * 0.205, min: 16, max: 24)
                self.originalLineLimit = 1
                self.translationLineLimit = 2
                self.originalLineSpacing = 2
                self.translationLineSpacing = 3
            } else {
                self.sectionSpacing = 8
                self.originalFontSize = Self.clamp(width * 0.042, min: 11, max: 14)
                self.translationFontSize = Self.clamp(width * 0.060, min: 15, max: 22)
                self.originalLineLimit = 2
                self.translationLineLimit = 4
                self.originalLineSpacing = 2
                self.translationLineSpacing = 4
            }
        }
    }

    private static func clamp(_ value: CGFloat, min minVal: CGFloat, max maxVal: CGFloat) -> CGFloat {
        Swift.min(Swift.max(value, minVal), maxVal)
    }
}
