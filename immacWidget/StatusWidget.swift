import AppIntents
import AppKit
import SwiftUI
import WidgetKit

@main
struct ImmacWidgets: WidgetBundle {
    var body: some Widget { StatusWidget() }
}

struct StatusWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetLink.kind, provider: StatusProvider()) { StatusView(entry: $0) }
            .configurationDisplayName("Library Status")
            .description("Shows what immac is doing. Click the icon to sync, or drop photos and videos on it to upload.")
            .supportedFamilies([.systemSmall, .systemMedium])
            // The app has to know where the icon is
            .contentMarginsDisabled()
    }
}

struct StatusEntry: TimelineEntry {
    var date: Date
    var snapshot: WidgetSnapshot
}

struct StatusProvider: TimelineProvider {
    /// The app tells about everything important. This only brings the figures and times up to date.
    private static let refreshTime: TimeInterval = 30 * 60

    func placeholder(in context: Context) -> StatusEntry { StatusEntry(date: .now, snapshot: .example) }

    func getSnapshot(in context: Context, completion: @escaping (StatusEntry) -> Void) {
        completion(StatusEntry(date: .now, snapshot: current ?? .example))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<StatusEntry>) -> Void) {
        WidgetLayout.save(context.displaySize, family: context.family.rawValue)
        WidgetLink.post(WidgetLink.shown)
        let snapshot = current ?? WidgetSnapshot(isAppOpen: false)
        var entries = [StatusEntry(date: .now, snapshot: snapshot)]
        if let end = snapshot.endsAt {
            if end > .now {
                entries.append(StatusEntry(date: end, snapshot: snapshot.settled()))
            } else {
                entries = [StatusEntry(date: .now, snapshot: snapshot.settled())]
            }
        }
        completion(Timeline(entries: entries, policy: .after(.now + Self.refreshTime)))
    }

    private var current: WidgetSnapshot? {
        guard var snapshot = WidgetSnapshot.load() else { return nil }
        // It may have crashed without saying so
        if NSRunningApplication.runningApplications(withBundleIdentifier: WidgetLink.appId).isEmpty { snapshot.isAppOpen = false }
        return snapshot
    }
}

/// Runs in the widget's process, so it asks the app. When this returns, macOS shows the widget anew.
struct SyncIntent: AppIntent {
    static let title: LocalizedStringResource = "Sync Library"
    static let isDiscoverable = false

    func perform() async throws -> some IntentResult {
        let start = Date()
        WidgetLink.post(WidgetLink.syncRequested)
        while Date().timeIntervalSince(start) < WidgetLink.patience {
            try await Task.sleep(for: .milliseconds(250))
            if let answer = WidgetSnapshot.load()?.answeredAt, answer >= start { break }
        }
        return .result()
    }
}

// MARK: - Views

struct StatusView: View {
    let entry: StatusEntry
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var colorScheme

    private var snapshot: WidgetSnapshot { entry.snapshot }
    private var isDark: Bool { colorScheme == .dark }
    private var style: IconStyle { IconStyle(rawValue: snapshot.iconStyle) ?? .standard }
    private var lines: [WidgetSnapshot.Line] { snapshot.isAppOpen ? snapshot.lines : [] }

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            VStack(alignment: .leading, spacing: 0) {
                icon
                Spacer(minLength: 8)
                status
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if family == .systemMedium { figures.frame(width: 140, alignment: .leading) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(WidgetLayout.padding)
        .containerBackground(for: .widget) { Color(cgColor: style.background(isDark: isDark)) }
        .widgetURL(lines.first.map { WidgetLink.status($0.kind) } ?? WidgetLink.open)
    }

    @ViewBuilder
    private var icon: some View {
        if snapshot.isAppOpen {
            Button(intent: SyncIntent()) { blades }
                .buttonStyle(.plain)
                .accessibilityLabel("Sync Now")
        } else {
            blades.opacity(0.4)
        }
    }

    private var blades: some View {
        BladesView(look: snapshot.isAppOpen ? snapshot.look : .idle, style: style, isDark: isDark)
            .frame(width: WidgetLayout.iconSize, height: WidgetLayout.iconSize)
            .contentShape(.rect)
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 3) {
            if lines.isEmpty {
                Text(snapshot.isAppOpen ? "Up to date" : "immac isn't open")
                    .font(.system(size: 14, weight: .semibold))
            }
            ForEach(lines.prefix(family == .systemMedium ? 2 : 1), id: \.kind) { line in
                Link(destination: WidgetLink.status(line.kind)) {
                    Text(line.text)
                        .font(.system(size: 13, weight: .semibold).monospacedDigit())
                        .lineLimit(lines.count > 1 && family == .systemMedium ? 1 : 3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                }
            }
            if family != .systemMedium, lines.count > 1 {
                Text("and \(lines.count - 1) more").font(.system(size: 11)).foregroundStyle(.secondary)
            } else if let date = snapshot.lastSyncedAt {
                Text(syncText(date)).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        // Blinks until SyncIntent returns, which is when the app has finished syncing
        .invalidatableContent()
    }

    private func syncText(_ date: Date) -> String {
        let isToday = Calendar.current.isDate(date, inSameDayAs: entry.date)
        return "Synced " + (isToday ? date.formatted(date: .omitted, time: .shortened) : date.formatted(.dateTime.month().day()))
    }

    private var figures: some View {
        VStack(alignment: .leading, spacing: 0) {
            figure(snapshot.photos, "photo", "photos")
            Spacer(minLength: 4)
            figure(snapshot.videos, "video", "videos")
            Spacer(minLength: 4)
            if let fraction = snapshot.storageFraction, let label = snapshot.storageLabel {
                VStack(alignment: .leading, spacing: 5) {
                    Capsule().fill(.primary.opacity(0.15))
                        .overlay(alignment: .leading) {
                            Capsule().fill(Color(cgColor: style.blades(isDark: isDark)[2]))
                                .frame(width: max(140 * min(max(fraction, 0), 1), 5))
                        }
                        .frame(height: 5)
                    Text(label).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
                }
            }
        }
    }

    @ViewBuilder
    private func figure(_ count: Int?, _ one: String, _ many: String) -> some View {
        if let count {
            VStack(alignment: .leading, spacing: 0) {
                Text(count, format: .number).font(.system(size: 18, weight: .semibold))
                Text(count == 1 ? one : many).font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }
}

/// The app icon's blades: in its colors while nothing is going on, otherwise as in the menu bar.
private struct BladesView: View {
    let look: BladeLook
    let style: IconStyle
    let isDark: Bool
    private static let pixels = 160

    var body: some View {
        if let picture {
            Image(decorative: picture, scale: 1)
                .resizable()
                // Keeps the colors, which tell the status, when widgets are clear or tinted
                .widgetAccentedRenderingMode(.fullColor)
                .scaledToFit()
        }
    }

    private var picture: CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: Self.pixels, height: Self.pixels, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        let area = CGRect(x: 0, y: 0, width: Self.pixels, height: Self.pixels)
        if look == .idle {
            let colors = style.blades(isDark: isDark)
            IconBlades.draw(in: area, context) { colors[$0] }
        } else {
            look.draw(in: area, context, isDark: isDark)
        }
        return context.makeImage()
    }
}

extension WidgetSnapshot {
    /// For the widget gallery.
    static let example = WidgetSnapshot(
        lastSyncedAt: .now, photos: 12_480, videos: 312, storageLabel: "1.2 TB of 2 TB", storageFraction: 0.6
    )
}
