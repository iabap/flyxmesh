import CoreText
import FlyxMeshKit
import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct FlyxPage<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) { content }
                .frame(maxWidth: 700)
                .padding(.horizontal, FlyxTheme.pageGutter)
                .padding(.top, 8)
                .frame(maxWidth: .infinity)
        }
        .flyxScrollBottomMargin(26)
        .scrollDismissesKeyboard(.interactively)
        .background(FlyxTheme.canvas)
    }
}

struct FlyxCard<Content: View>: View {
    var spacing: CGFloat = 14
    var padding: CGFloat = 16
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) { content }
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .flyxCardSurface()
    }
}

extension View {
    func flyxScrollBottomMargin(_ defaultMargin: CGFloat = 0) -> some View {
        let margin: CGFloat
        if #available(iOS 26.0, *) {
            margin = 72
        } else {
            margin = defaultMargin
        }
        return contentMargins(.bottom, margin, for: .scrollContent)
    }

    func flyxCardSurface() -> some View {
        background(FlyxTheme.surface, in: RoundedRectangle(cornerRadius: FlyxTheme.radius))
            .overlay(RoundedRectangle(cornerRadius: FlyxTheme.radius)
                .strokeBorder(FlyxTheme.hairline, lineWidth: 1).allowsHitTesting(false))
    }

    func flyxInputSurface() -> some View {
        padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(FlyxTheme.inset, in: RoundedRectangle(cornerRadius: 10))
    }

    func flyxListRow() -> some View {
        listRowBackground(FlyxTheme.surface)
            .listRowSeparatorTint(FlyxTheme.hairline)
    }
}

struct FlyxSectionTitle: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title).font(.system(.headline, weight: .semibold))
            .accessibilityAddTraits(.isHeader)
    }
}

struct FlyxBadge: View {
    let title: String
    var tone = FlyxTheme.textMuted
    var symbol: String?

    var body: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).font(.system(size: 9, weight: .semibold)) }
            Text(title).lineLimit(1)
        }
        .font(.caption2.weight(.semibold))
        .monospacedDigit()
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .foregroundStyle(tone)
        .background(tone.opacity(0.10), in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

enum FlyxFlag {
    private static let supportsTaiwanFlag: Bool = {
        if Locale.current.region?.identifier.uppercased() == "CN" { return false }
        guard let tw = glyph(for: "🇹🇼"), tw != 0 else { return false }
        return tw != glyph(for: "🇽🇽")
    }()

    private static func glyph(for emoji: String) -> CGGlyph? {
        let font = CTFontCreateWithName("AppleColorEmoji" as CFString, 20, nil)
        let attr = NSAttributedString(string: emoji, attributes: [.font: font])
        let line = CTLineCreateWithAttributedString(attr)
        guard let runs = CTLineGetGlyphRuns(line) as? [CTRun], runs.count == 1,
              let run = runs.first, CTRunGetGlyphCount(run) == 1 else { return nil }
        var glyph: CGGlyph = 0
        CTRunGetGlyphs(run, CFRange(location: 0, length: 1), &glyph)
        return glyph
    }

    static func isRenderable(_ flag: String) -> Bool {
        flag == "🇹🇼" ? supportsTaiwanFlag : true
    }

    static func regionCode(from flag: String) -> String? {
        guard flag.count == 1, let ch = flag.first, ch.unicodeScalars.count == 2,
              ch.unicodeScalars.allSatisfy({ (0x1F1E6...0x1F1FF).contains($0.value) }) else { return nil }
        return String(ch.unicodeScalars.compactMap { Unicode.Scalar($0.value - 0x1F1E6 + 65).map(Character.init) })
    }

    static func safeFlag(_ flag: String) -> String {
        isRenderable(flag) ? flag : "🌐"
    }

    static func safeLabeledName(_ name: String) -> String {
        let flag = CountryFlag.flag(for: name)
        guard !isRenderable(flag) else { return CountryFlag.labeledName(name) }
        let clean = CountryFlag.unflaggedName(name)
        return clean.isEmpty ? "🌐" : "🌐 \(clean)"
    }
}

struct FlyxFlagView: View {
    let flag: String
    var size: CGFloat = 17

    var body: some View {
        if FlyxFlag.isRenderable(flag) {
            Text(flag).font(.system(size: size))
        } else if let code = FlyxFlag.regionCode(from: flag) {
            Text(code)
                .font(.system(size: max(8, size * 0.56), weight: .heavy, design: .rounded))
                .foregroundStyle(FlyxTheme.accent)
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .background(FlyxTheme.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                .accessibilityLabel(code)
        } else {
            Text("🌐").font(.system(size: size))
        }
    }
}

struct FlyxChip: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(selected ? .semibold : .medium))
                .lineLimit(1)
                .foregroundStyle(selected ? FlyxTheme.onAccent : FlyxTheme.textMuted)
                .padding(.horizontal, 13)
                .frame(minHeight: 34)
                .background(selected ? FlyxTheme.accent : FlyxTheme.raised, in: Capsule())
                .overlay(Capsule().strokeBorder(selected ? .clear : FlyxTheme.hairline, lineWidth: 1))
                .padding(.vertical, 5)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct FlyxPrimaryButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.subheadline.weight(.semibold))
            .foregroundStyle(FlyxTheme.onAccent)
            .frame(maxWidth: .infinity, minHeight: FlyxTheme.touchHeight)
            .background(FlyxTheme.accent.opacity(isEnabled ? 1 : 0.45), in: RoundedRectangle(cornerRadius: 10))
            .opacity(configuration.isPressed ? 0.84 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

struct FlyxSearch: View {
    let prompt: String
    @Binding var text: String
    @FocusState private var fieldFocused: Bool

    var body: some View {
        HStack(spacing: 0) {
            Button {
                fieldFocused = true
            } label: {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(FlyxTheme.textMuted)
                    .frame(width: FlyxTheme.touchHeight, height: FlyxTheme.touchHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHidden(true)
            TextField(prompt, text: $text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($fieldFocused)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(FlyxTheme.textMuted)
                        .frame(width: FlyxTheme.touchHeight, height: FlyxTheme.touchHeight)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("清除搜索")
            }
        }
        .font(.subheadline)
        .padding(.trailing, text.isEmpty ? 12 : 0)
        .background(FlyxTheme.inset, in: RoundedRectangle(cornerRadius: 10))
    }
}

struct FlyxEmpty: View {
    let title: String
    let message: String
    let icon: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.title3.weight(.medium))
                .foregroundStyle(FlyxTheme.accent)
                .frame(width: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(message).font(.footnote).foregroundStyle(FlyxTheme.textMuted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct LatencyBadge: View {
    var result: NodeLatencyResult?
    var testing = false

    var body: some View {
        if testing {
            FlyxBadge(title: "测速中")
        } else if let result, let error = result.error {
            FlyxBadge(title: result.isTimeout ? "超时" : "失败", tone: result.isTimeout ? FlyxTheme.orange : FlyxTheme.bad)
                .accessibilityHint(error)
        } else if let milliseconds = result?.latencyMS {
            FlyxBadge(title: "\(milliseconds) ms", tone: FlyxTheme.latency(milliseconds))
        } else {
            FlyxBadge(title: "未测速")
        }
    }
}

extension NodeLatencyResult {
    var isTimeout: Bool {
        let message = error?.lowercased() ?? ""
        return message.contains("timed out") || message.contains("timeout") || message.contains("超时") || message.contains("-1001")
    }
}

struct FormatPicker: View {
    @Binding var value: SubscriptionFormat?

    var body: some View {
        Picker("订阅格式", selection: $value) {
            Text("自动识别").tag(SubscriptionFormat?.none)
            ForEach(SubscriptionFormat.allCases, id: \.self) { item in
                Text(item.title).tag(Optional(item))
            }
        }
    }
}

struct QuotaDetails: View {
    var meta: SubscriptionMeta?

    private var used: Int64 {
        let (total, overflow) = max(0, meta?.uploadBytes ?? 0)
            .addingReportingOverflow(max(0, meta?.downloadBytes ?? 0))
        return overflow ? Int64.max : total
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let limit = meta?.totalBytes, limit > 0 {
                let fraction = min(1, Double(used) / Double(limit))
                ProgressView(value: fraction)
                    .tint(fraction >= 0.9 ? FlyxTheme.amber : FlyxTheme.accent)
                    .accessibilityLabel("已用订阅流量")
                ViewThatFits(in: .horizontal) {
                    HStack {
                        usage(limit)
                        Spacer()
                        expiry
                    }
                    VStack(alignment: .leading, spacing: 4) { usage(limit); expiry }
                }
            } else {
                Text("暂无流量配额").font(.footnote)
                expiry
            }
        }
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(FlyxTheme.textMuted)
    }

    private func usage(_ limit: Int64) -> some View {
        Text("\(FlyxFormat.bytes(used)) / \(FlyxFormat.bytes(limit))")
    }

    private var expiry: some View {
        Group {
            if let timestamp = meta?.expireTime, timestamp > 0, timestamp < 253_402_300_800 {
                Text("到期 \(Date(timeIntervalSince1970: TimeInterval(timestamp)).formatted(date: .abbreviated, time: .omitted))")
            }
        }
    }
}

enum FlyxFormat {
    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .binary)
    }

    static func rate(_ count: Int64) -> String { "\(bytes(count))/s" }

    static func webURL(_ input: String) -> URL? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: value), let scheme = components.scheme?.lowercased(),
              ["http", "https"].contains(scheme), components.host?.isEmpty == false,
              components.user == nil, components.password == nil else { return nil }
        return components.url
    }

    static func readFile(_ url: URL, maxBytes: Int = 8 << 20) throws -> Data {
        let secured = url.startAccessingSecurityScopedResource()
        defer { if secured { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
        guard data.count <= maxBytes else { throw FlyxMeshError.invalid("文件超过大小限制。") }
        return data
    }
}

struct FlyxJSONDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data

    init(_ data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
