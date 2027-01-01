import AppIntents
import Photos
import SwiftUI
import WidgetKit

@main
struct PhwotoWidgetBundle: WidgetBundle {
    var body: some Widget { PhwotoWidget() }
}

struct PhwotoWidget: Widget {
    nonisolated static let kind = "PhwotoWidget"

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: Self.kind, intent: PhotoWidgetIntent.self, provider: PhotoProvider()) { entry in
            PhotoWidgetView(entry: entry)
        }
        .configurationDisplayName("Photos")
        .description("Cycles through all your photos, or just the ones matching a search.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge])
        .contentMarginsDisabled()
    }
}

// MARK: Configuration

extension PhotoOrder: AppEnum {
    static var typeDisplayRepresentation: TypeDisplayRepresentation { "Order" }
    static var caseDisplayRepresentations: [PhotoOrder: DisplayRepresentation] {
        [.shuffle: "Shuffle", .newest: "Newest First", .oldest: "Oldest First"]
    }
}

enum ChangeInterval: Int, AppEnum {
    case fiveMinutes = 5, fifteenMinutes = 15, thirtyMinutes = 30, hour = 60, fourHours = 240, day = 1440

    static var typeDisplayRepresentation: TypeDisplayRepresentation { "Interval" }
    static var caseDisplayRepresentations: [ChangeInterval: DisplayRepresentation] {
        [.fiveMinutes: "5 Minutes", .fifteenMinutes: "15 Minutes", .thirtyMinutes: "30 Minutes",
         .hour: "Hour", .fourHours: "4 Hours", .day: "Day"]
    }
}

/// A search to choose in the widget's settings. Its id is the search text, which is empty for all photos.
struct PhotoSearch: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation { "Search" }
    static var defaultQuery: PhotoSearchQuery { PhotoSearchQuery() }
    static var allPhotos: PhotoSearch { PhotoSearch(id: "") }

    var id: String
    var detail: String?
    var symbol = "magnifyingglass"

    var displayRepresentation: DisplayRepresentation {
        if id.isEmpty { return DisplayRepresentation(title: "All Photos", image: .init(systemName: "photo.on.rectangle")) }
        return DisplayRepresentation(title: "\(id)", subtitle: detail.map { "\($0)" }, image: .init(systemName: symbol))
    }
}

extension PhotoSearch {
    init(_ suggestion: SearchSuggestion) {
        self.init(id: suggestion.search, detail: "\(suggestion.kind.name.localizedCapitalized), \(photoCount(suggestion.count))",
                  symbol: suggestion.kind.symbol)
    }
}

struct PhotoSearchQuery: EntityStringQuery {
    private var store: PhotoStore? { PhotoStore(url: PhotoStore.sharedURL, create: false) }

    func entities(for identifiers: [String]) async throws -> [PhotoSearch] {
        identifiers.map { PhotoSearch(id: $0) }
    }

    func entities(matching string: String) async throws -> [PhotoSearch] {
        let typed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return [.allPhotos] }
        guard let store else { return [PhotoSearch(id: typed)] }
        let suggested = store.suggestions(for: typed, from: store.searchTerms(), limit: 12).map(PhotoSearch.init)
        // What was typed can always be chosen as it is, even if nothing matches it yet.
        if suggested.contains(where: { $0.id.lowercased() == typed.lowercased() }) { return suggested }
        let count = store.count(PhotoFilter(search: typed))
        return suggested + [PhotoSearch(id: typed, detail: "As typed, \(photoCount(count))")]
    }

    func suggestedEntities() async throws -> [PhotoSearch] {
        guard let store else { return [.allPhotos] }
        let albums = store.albumNames().map { PhotoSearch(id: $0, detail: "Album", symbol: SearchTerm.Kind.album.symbol) }
        let labels = store.commonLabels(limit: 20).map { PhotoSearch(id: $0) }
        var seen: Set<String> = []
        return ([.allPhotos] + albums + labels).filter { seen.insert($0.id.lowercased()).inserted }
    }

    func defaultResult() async -> PhotoSearch? { .allPhotos }
}

struct PhotoWidgetIntent: WidgetConfigurationIntent {
    static var title: LocalizedStringResource { "Photos" }
    static var description: IntentDescription { "Choose which photos to show." }

    @Parameter(title: "Search", description: "Which photos to show.")
    var search: PhotoSearch?

    @Parameter(title: "Order", default: .shuffle)
    var order: PhotoOrder

    @Parameter(title: "Change Every", default: .fifteenMinutes)
    var interval: ChangeInterval

    @Parameter(title: "Include Screenshots", default: true)
    var includeScreenshots: Bool

    @Parameter(title: "Show Date", default: false)
    var showDate: Bool

    var filter: PhotoFilter {
        PhotoFilter(search: (search?.id ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                    order: order, includeScreenshots: includeScreenshots)
    }

    var rotationKey: String {
        "\(order.rawValue)|\(interval.rawValue)|\(includeScreenshots)|\(filter.search.lowercased())"
    }
}

struct NextPhotoIntent: AppIntent {
    static var title: LocalizedStringResource { "Next Photo" }
    static var isDiscoverable: Bool { false }

    @Parameter(title: "Rotation")
    var rotationKey: String

    init() {}
    init(rotationKey: String) { self.rotationKey = rotationKey }

    func perform() async throws -> some IntentResult {
        var rotation = Rotation.load(rotationKey)
        rotation.skipRequested = true
        rotation.save(rotationKey)
        WidgetCenter.shared.reloadTimelines(ofKind: PhwotoWidget.kind)
        return .result()
    }
}

// MARK: Timeline

struct PhotoEntry: TimelineEntry {
    enum Content {
        case photo(PhotoItem, jpeg: Data)
        case message(String, symbol: String)
        case sample
    }

    var date: Date
    var content: Content
    var rotationKey = ""
    var showDate = false
}

struct PhotoProvider: AppIntentTimelineProvider {
    /// Several photos per reload, because iOS limits how often a widget may reload each day.
    /// iOS draws every entry of a timeline at once, though, in a widget's roughly 30 MB, so
    /// bigger widgets, whose photos cost more memory, plan fewer: 8 for small, 4 for medium
    /// and 3 for large.
    private static func slotsPerTimeline(_ size: CGSize) -> Int {
        let smallArea = 180.0 * 180.0
        let area = max(1, size.width * size.height)
        return max(3, min(8, Int((8 * smallArea / area).rounded())))
    }

    func placeholder(in context: Context) -> PhotoEntry {
        PhotoEntry(date: .now, content: .sample)
    }

    func snapshot(for intent: PhotoWidgetIntent, in context: Context) async -> PhotoEntry {
        let photo = PhotoStore(url: PhotoStore.sharedURL, create: false)?
            .next(after: Rotation.load(intent.rotationKey).current(at: .now)?.photo, filter: intent.filter, limit: 1).first
        if let photo, let jpeg = await jpeg(photo, context) {
            return entry(.now, photo, jpeg, intent)
        }
        return PhotoEntry(date: .now, content: .sample)
    }

    func timeline(for intent: PhotoWidgetIntent, in context: Context) async -> Timeline<PhotoEntry> {
        let now = Date.now
        let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard access == .authorized || access == .limited,
              let store = PhotoStore(url: PhotoStore.sharedURL, create: false), store.count() > 0 else {
            return message("Open Phwoto to load your photos", symbol: "photo.on.rectangle.angled", now)
        }

        let interval = TimeInterval(intent.interval.rawValue * 60)
        let filter = intent.filter
        let rotation = Rotation.load(intent.rotationKey)
            .planned(from: now, every: interval, count: Self.slotsPerTimeline(context.displaySize)) { store.next(after: $0, filter: filter, limit: $1) }
        guard let last = rotation.slots.last else {
            return message(emptyMessage(filter, store), symbol: "magnifyingglass", now)
        }
        rotation.save(intent.rotationKey)

        var entries: [PhotoEntry] = []
        for slot in rotation.slots {
            // A photo that fails to load is left out, so the one before it stays up longer.
            guard let jpeg = await jpeg(slot.photo, context) else { continue }
            entries.append(entry(entries.isEmpty ? now : slot.date, slot.photo, jpeg, intent))
        }
        if entries.isEmpty {
            return message("Photos couldn’t be loaded. Trying again soon.", symbol: "exclamationmark.icloud", now)
        }
        return Timeline(entries: entries, policy: .after(last.date.addingTimeInterval(interval)))
    }

    private func entry(_ date: Date, _ photo: PhotoItem, _ jpeg: Data, _ intent: PhotoWidgetIntent) -> PhotoEntry {
        PhotoEntry(date: date, content: .photo(photo, jpeg: jpeg), rotationKey: intent.rotationKey, showDate: intent.showDate)
    }

    private func message(_ text: String, symbol: String, _ now: Date) -> Timeline<PhotoEntry> {
        Timeline(entries: [PhotoEntry(date: now, content: .message(text, symbol: symbol))],
                 policy: .after(now.addingTimeInterval(30 * 60)))
    }

    private func emptyMessage(_ filter: PhotoFilter, _ store: PhotoStore) -> String {
        if filter.search.isEmpty { return "No photos to show" }
        if store.unlabelledCount() > 0 { return "No “\(filter.search)” photos yet. Open Phwoto to finish scanning." }
        return "No photos match “\(filter.search)”"
    }

    /// Kept compressed, at most 1000 px and 700,000 pixels (which only the large size
    /// reaches), to stay inside the widget's 30 MB memory limit.
    private func jpeg(_ photo: PhotoItem, _ context: Context) async -> Data? {
        let size = context.displaySize
        let scale = min(3, 1000 / max(size.width, size.height), (700_000 / max(1, size.width * size.height)).squareRoot())
        let pixels = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        guard let asset = PhotoLoader.asset(photo.id),
              let image = await PhotoLoader.image(asset, pixels: pixels, fill: true, exact: true, timeout: 2.5) else { return nil }
        return autoreleasepool { PhotoLoader.jpeg(image, croppedTo: pixels) }
    }
}

// MARK: View

struct PhotoWidgetView: View {
    var entry: PhotoEntry

    var body: some View {
        switch entry.content {
        case .photo(let photo, let jpeg):
            ZStack(alignment: .bottom) {
                if let image = UIImage(data: jpeg) {
                    // Drawn as content, not background, so it survives tinted and clear Home Screens.
                    Color.clear.overlay { fullColour(Image(uiImage: image).resizable()).scaledToFill() }.clipped()
                        .accessibilityLabel(photo.created.map { "Photo from \($0.formatted(date: .long, time: .omitted))" } ?? "Photo")
                }
                HStack(alignment: .bottom) {
                    if entry.showDate, let created = photo.created {
                        Text(created, format: .dateTime.day().month(.abbreviated).year())
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.7), radius: 3)
                            .padding(.leading, 16)
                            .padding(.bottom, 14)
                    }
                    Spacer(minLength: 0)
                    Button(intent: NextPhotoIntent(rotationKey: entry.rotationKey)) {
                        Image(systemName: "forward.fill")
                            .font(.caption)
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .background(.black.opacity(0.35), in: .circle)
                            .padding(10)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Next photo")
                }
            }
            .widgetURL(PhotoLink.url(photo.id))
            .containerBackground(.black, for: .widget)
        case .message(let text, let symbol):
            VStack(spacing: 8) {
                Image(systemName: symbol).font(.title2).foregroundStyle(.secondary)
                Text(text).font(.footnote).multilineTextAlignment(.center).minimumScaleFactor(0.8)
            }
            .padding()
            .containerBackground(.background, for: .widget)
        case .sample:
            Image(systemName: "photo.on.rectangle.angled")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .containerBackground(.background, for: .widget)
        }
    }

    @ViewBuilder private func fullColour(_ image: Image) -> some View {
        if #available(iOS 18.0, *) {
            image.widgetAccentedRenderingMode(.fullColor)
        } else {
            image
        }
    }
}
