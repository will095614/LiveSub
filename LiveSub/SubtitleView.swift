import SwiftUI

/// PiP 浮窗裡顯示的字幕：原文小字（即時 partial 或上一句），譯文大字。
struct SubtitleView: View {
    @ObservedObject var translator: Translator

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(displayOriginal)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.65))
                .lineLimit(2)
            Text(translator.latestTranslated.isEmpty ? "等待字幕…" : translator.latestTranslated)
                .font(.headline)
                .foregroundStyle(.white)
                .lineLimit(3)
                .minimumScaleFactor(0.8)
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(Color.black.opacity(0.88))
    }

    private var displayOriginal: String {
        translator.partialOriginal.isEmpty ? translator.latestOriginal : translator.partialOriginal
    }
}
