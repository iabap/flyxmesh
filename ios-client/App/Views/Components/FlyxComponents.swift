import FlyxMeshKit
import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct FlyxPage<Content: View>: View {
    var maximumWidth: CGFloat = 700
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) { content }
                .frame(maxWidth: maximumWidth)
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
                .strokeBorder(FlyxTheme.hairline, lineWidth: 0.6).allowsHitTesting(false))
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

struct FlyxChip: View {
    let title: String
    let selected: Bool
    var isNode = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if isNode { FlyxRouteLabel(name: title) }
                else { Text(title) }
            }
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

/// Keep labels at the user's text size. Switch to a menu when even one
/// unabridged segment would make the row wider than its container.
struct FlyxSegments<Item: Hashable, Preview: View>: View {
    let title: String
    let items: [Item]
    @Binding var selection: Item
    let label: (Item) -> String
    let preview: (Item) -> Preview
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate

    init(_ title: String, _ items: [Item], selection: Binding<Item>,
         label: @escaping (Item) -> String) where Preview == EmptyView {
        self.init(title, items, selection: selection, label: label) { _ in EmptyView() }
    }

    init(_ title: String, _ items: [Item], selection: Binding<Item>, label: @escaping (Item) -> String,
         @ViewBuilder preview: @escaping (Item) -> Preview) {
        self.title = title
        self.items = items
        _selection = selection
        self.label = label
        self.preview = preview
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 2) {
                ForEach(items, id: \.self) { item in
                    let active = selection == item
                    Button {
                        if !active { selection = item }
                    } label: {
                        VStack(spacing: 5) {
                            preview(item)
                            Text(label(item))
                                .font(.subheadline.weight(active ? .semibold : .medium))
                                .foregroundStyle(active ? FlyxTheme.accent : FlyxTheme.textMuted)
                        }
                        .padding(.vertical, 6)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 7)
                        .frame(maxWidth: .infinity, minHeight: FlyxTheme.touchHeight)
                        .contentShape(Rectangle())
                        .background {
                            if active {
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(FlyxTheme.raised)
                                    .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
                                    .overlay {
                                        let strong = differentiate || contrast == .increased
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .strokeBorder(strong ? FlyxTheme.accent : FlyxTheme.hairline,
                                                          lineWidth: strong ? 2 : 0.75)
                                    }
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            .padding(3)
            .background(FlyxTheme.inset, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .accessibilityElement(children: .contain)
            .accessibilityLabel(title)

            Menu {
                Picker(title, selection: $selection) {
                    ForEach(items, id: \.self) { Text(label($0)).tag($0) }
                }
            } label: {
                HStack(spacing: 8) {
                    preview(selection)
                    VStack(alignment: .leading, spacing: 3) {
                        if Preview.self == EmptyView.self {
                            Text(title).font(.caption).foregroundStyle(FlyxTheme.textMuted)
                        }
                        Text(label(selection)).font(.subheadline.weight(.semibold))
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up.chevron.down").font(.footnote.weight(.medium))
                }
                .foregroundStyle(FlyxTheme.accent)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(minHeight: FlyxTheme.touchHeight)
                .background(FlyxTheme.inset, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(title)
            .accessibilityValue(label(selection))
        }
    }
}

/// Keep the selected count visible even when the rest of the filters move into a menu.
struct FlyxFilters<Item: Hashable>: View {
    let items: [Item]
    let selected: Item
    let identifier: String
    let label: (Item) -> String
    let choose: (Item) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(items.count)
            if items.count > 4 { row(4) }
            if items.count > 3 { row(3) }
            if items.count > 2 { row(2) }
            menu(compact: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ limit: Int) -> some View {
        var visible = Array(items.prefix(limit))
        if !visible.contains(selected), !visible.isEmpty { visible[visible.count - 1] = selected }
        return HStack(spacing: 6) {
            ForEach(visible, id: \.self) { item in
                FlyxChip(title: label(item), selected: selected == item) { choose(item) }
                    .accessibilityIdentifier("\(identifier).\(item)")
            }
            if items.count > limit { menu(compact: false) }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func menu(compact: Bool) -> some View {
        Menu {
            ForEach(items, id: \.self) { item in
                Button { choose(item) } label: {
                    if selected == item {
                        Label(label(item), systemImage: "checkmark")
                    } else {
                        Text(label(item))
                    }
                }
                .accessibilityIdentifier("\(identifier).\(item)")
            }
        } label: {
            HStack(spacing: 6) {
                if compact {
                    Text(label(selected)).font(.subheadline.weight(.medium)).monospacedDigit()
                }
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .font(.title3)
            }
            .foregroundStyle(FlyxTheme.accent)
            .frame(minWidth: FlyxTheme.touchHeight, minHeight: FlyxTheme.touchHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("全部筛选条件")
        .accessibilityValue(label(selected))
        .accessibilityIdentifier("\(identifier).menu")
    }
}

struct FlyxPrimaryButtonStyle: ButtonStyle {
    var expanded = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.subheadline.weight(.semibold))
            .foregroundStyle(FlyxTheme.onAccent)
            .padding(.horizontal, expanded ? 0 : 14)
            .frame(maxWidth: expanded ? .infinity : nil, minHeight: FlyxTheme.touchHeight)
            .background(FlyxTheme.accent.opacity(isEnabled ? 1 : 0.45), in: RoundedRectangle(cornerRadius: 10))
            .opacity(configuration.isPressed ? 0.84 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

struct FlyxSearch: View {
    let prompt: String
    @Binding var text: String
    var focus: FocusState<Bool>.Binding?
    @FocusState private var fieldFocused: Bool

    var body: some View {
        let inputFocus = focus ?? $fieldFocused
        HStack(spacing: 0) {
            Button {
                inputFocus.wrappedValue = true
            } label: {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(FlyxTheme.textMuted)
                    .frame(width: FlyxTheme.touchHeight, height: FlyxTheme.touchHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHidden(true)
            TextField(prompt, text: $text, prompt: Text(prompt).foregroundColor(FlyxTheme.textMuted))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused(inputFocus)
                .onSubmit { inputFocus.wrappedValue = false }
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

struct SubscriptionRefreshButton: View {
    @Environment(AppStore.self) private var store
    let feed: SubscriptionFeed
    var compact = false

    var body: some View {
        let busy = store.syncing.contains(feed.id)
        let canStop = store.canCancelSync(feed)
        let action = canStop ? "取消下载" : busy ? "同步中" : feed.syncError == nil ? "同步" : "重试"
        Button {
            if canStop { store.cancelSync(feed) }
            else { Task { await store.sync(feed) } }
        } label: {
            HStack(spacing: 5) {
                if busy {
                    ProgressView().controlSize(.small)
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                } else {
                    Image(systemName: feed.syncError == nil ? "arrow.triangle.2.circlepath" : "arrow.clockwise")
                        .accessibilityHidden(true)
                }
                if !compact || canStop {
                    Text(compact ? "取消" : action).font(.footnote.weight(.semibold))
                        .fixedSize().accessibilityHidden(true)
                }
            }
            .foregroundStyle(FlyxTheme.accent)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busy && !canStop)
        .accessibilityLabel("\(action) · \(feed.name)")
    }
}

struct SubscriptionSyncNotice: View {
    let feed: SubscriptionFeed
    var expanded = false

    var body: some View {
        if let message = feed.syncError, !message.isEmpty {
            let tone = feed.partialSync ? FlyxTheme.amber : FlyxTheme.bad
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: "exclamationmark.circle").foregroundStyle(tone)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    let heading = feed.partialSync ? "部分格式未更新" : "本次同步失败"
                    if let date = feed.attemptedAt {
                        Text("\(heading) · \(date.formatted(.dateTime.month(.defaultDigits).day().hour().minute()))")
                            .foregroundStyle(tone).fontWeight(.semibold)
                    } else {
                        Text(heading).foregroundStyle(tone).fontWeight(.semibold)
                    }
                    Text(LogStore.redact(message))
                        .foregroundStyle(FlyxTheme.textPrimary)
                        .lineLimit(expanded ? nil : 2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.caption)
            .padding(10)
            .background(tone.opacity(0.07), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .accessibilityElement(children: .combine)
        }
    }
}

struct QuotaDetails: View {
    var meta: SubscriptionMeta?
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 5 : 9) {
            if let total = meta?.totalBytes, total > 0,
               let used = meta?.usedBytes, let remaining = meta?.remainingBytes {
                let fraction = Double(used) / Double(total)
                let tone = remaining == 0 ? FlyxTheme.bad : fraction >= 0.9 ? FlyxTheme.amber : FlyxTheme.accent
                let balanceTone = fraction >= 0.9 ? tone : FlyxTheme.textPrimary
                ViewThatFits(in: .horizontal) {
                    HStack { balance(remaining, tone: balanceTone); Spacer(minLength: 8); limit(total) }
                    VStack(alignment: .leading, spacing: 3) { balance(remaining, tone: balanceTone); limit(total) }
                }
                ProgressView(value: min(1, fraction))
                    .tint(tone)
                    .accessibilityLabel("已用订阅流量")
                if !compact {
                    Text("已用 \(FlyxFormat.bytes(used)) · \(fraction.formatted(.percent.precision(.fractionLength(0...1))))")
                }
            } else if let total = meta?.totalBytes, total > 0 {
                limit(total)
            } else if !compact || meta?.usedBytes != nil || meta?.totalBytes == 0 {
                let quota = meta?.totalBytes == 0 ? "不限流量" : "未提供流量配额"
                Text(meta?.usedBytes.map { "已用 \(FlyxFormat.bytes($0)) · \(quota)" } ?? quota)
            }
            if let date = meta?.expiryDate {
                TimelineView(.periodic(from: .now, by: 60)) { time in
                    let days = Int(ceil(date.timeIntervalSince(time.date) / 86_400))
                    let label = days <= 0 ? "已到期" : days == 1 ? "24 小时内到期" : "\(days) 天后到期"
                    let tone = days <= 0 ? FlyxTheme.bad : days <= 7 ? FlyxTheme.amber : FlyxTheme.textMuted
                    let dateText = date.formatted(date: .abbreviated, time: .omitted)
                    Label {
                        ViewThatFits(in: .horizontal) {
                            Text("\(label) · \(dateText)")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(label)
                                Text(dateText)
                            }
                        }
                    } icon: {
                        Image(systemName: days <= 7 ? "clock.badge.exclamationmark" : "calendar")
                    }
                    .foregroundStyle(tone)
                    .fontWeight(days <= 7 ? .medium : .regular)
                    .accessibilityElement(children: .combine)
                }
            } else if meta?.expireTime == 0 {
                Label("无到期限制", systemImage: "infinity")
            }
        }
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(FlyxTheme.textMuted)
    }

    private func balance(_ remaining: Int64, tone: Color) -> some View {
        Text(remaining == 0 ? "流量已用尽" : "剩余 \(FlyxFormat.bytes(remaining))")
            .font(compact ? .caption.weight(.semibold) : .title3.weight(.semibold))
            .foregroundStyle(tone)
    }

    private func limit(_ total: Int64) -> some View {
        Text("总配额 \(FlyxFormat.bytes(total))")
    }
}

enum FlyxFormat {
    static func bytes(_ count: Int64) -> String {
        count == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: count, countStyle: .binary)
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
