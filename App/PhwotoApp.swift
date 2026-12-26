import Photos
import SwiftUI
import UIKit

@main
struct PhwotoApp: App {
    @Environment(\.scenePhase) private var scenePhase

    init() { Indexer.registerBackgroundTask() }

    var body: some Scene {
        WindowGroup { ContentView() }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .active: Indexer.shared.start()
                case .background: Indexer.scheduleBackgroundTask()
                default: break
                }
            }
    }
}

struct ContentView: View {
    private var indexer = Indexer.shared
    @State private var search = ""
    @State private var results: [PhotoItem] = []
    @State private var matchCount = 0
    @State private var terms: [SearchTerm] = []
    @State private var suggestions: [SearchSuggestion] = []
    @State private var opened: OpenedPhoto?
    @State private var showingHelp = false

    private struct OpenedPhoto: Identifiable { let id: String }
    private struct Query: Equatable { var search: String; var revision: Int }
    private struct Typed: Equatable { var search: String; var terms: Int }

    var body: some View {
        NavigationStack {
            Group {
                if indexer.hasAccess { library } else { welcome }
            }
            .navigationTitle("Phwoto")
        }
        .fullScreenCover(item: $opened) { PhotoViewer(id: $0.id) }
        .sheet(isPresented: $showingHelp) { WidgetHelp() }
        .onOpenURL { url in opened = PhotoLink.id(url).map(OpenedPhoto.init) }
    }

    private var library: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if indexer.unlabelled > 0 { progress }
                if search.isEmpty, !commonLabels.isEmpty { suggestionRow }
                Text(search.isEmpty ? "\(matchCount) photos" : "\(matchCount) matching “\(search)”")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
            }
            .padding(.top, 8)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 2)], spacing: 2) {
                ForEach(results, id: \.id) { photo in
                    Button { opened = OpenedPhoto(id: photo.id) } label: { Thumbnail(id: photo.id) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(photo.created.map { "Photo from \($0.formatted(date: .long, time: .omitted))" } ?? "Photo")
                }
            }
        }
        .overlay {
            if results.isEmpty, !search.isEmpty {
                ContentUnavailableView.search(text: search)
            }
        }
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "dog, beach, 2023, album, place")
        .searchSuggestions {
            ForEach(suggestions, id: \.self) { suggestion in
                HStack {
                    Label(suggestion.search, systemImage: suggestion.kind.symbol)
                    Spacer()
                    Text(suggestion.count, format: .number).foregroundStyle(.secondary)
                }
                .foregroundStyle(.primary)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(suggestion.search), \(suggestion.kind.name), \(suggestion.count) photos")
                .searchCompletion(suggestion.search)
            }
        }
        .toolbar {
            Button("Add Widget", systemImage: "plus.square.on.square") { showingHelp = true }
        }
        .task(id: Query(search: search, revision: indexer.revision)) { await runSearch() }
        .task(id: indexer.revision) { await loadTerms() }
        .task(id: Typed(search: search, terms: terms.count)) { await suggest() }
    }

    private var commonLabels: [String] {
        terms.lazy.filter { $0.kind == .label }.prefix(20).map(\.text)
    }

    private var progress: some View {
        ProgressView(value: Double(indexer.total - indexer.unlabelled), total: Double(max(indexer.total, 1))) {
            Text("Scanning photos for search").font(.subheadline.weight(.medium))
        } currentValueLabel: {
            Text("\(indexer.total - indexer.unlabelled) of \(indexer.total). Keep Phwoto open to finish sooner.")
        }
        .padding(.horizontal)
    }

    private var suggestionRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                ForEach(commonLabels, id: \.self) { label in
                    Button(label) { search = label }.buttonStyle(.bordered).buttonBorderShape(.capsule)
                }
            }
            .padding(.horizontal)
        }
    }

    private var welcome: some View {
        ContentUnavailableView {
            Label("Your photos, on your Home Screen", systemImage: "photo.on.rectangle.angled")
        } description: {
            Text("Phwoto needs access to your photo library. Photos are scanned on this device and never uploaded. Approximate photo locations are sent to Apple to look up place names.")
        } actions: {
            if indexer.access == .notDetermined {
                Button("Allow Photo Access") { Task { await indexer.requestAccess() } }.buttonStyle(.borderedProminent)
            } else if let settings = URL(string: UIApplication.openSettingsURLString) {
                Link("Open Settings", destination: settings).buttonStyle(.borderedProminent)
            }
        }
    }

    private func runSearch() async {
        try? await Task.sleep(for: .milliseconds(200))
        guard !Task.isCancelled, let store = indexer.store else { return }
        let filter = PhotoFilter(search: search, order: .newest)
        let found = await Task.detached { (store.matches(filter, limit: 1000), store.count(filter)) }.value
        guard !Task.isCancelled else { return }
        (results, matchCount) = found
    }

    private func loadTerms() async {
        guard let store = indexer.store else { return }
        let found = await Task.detached { store.searchTerms() }.value
        guard !Task.isCancelled else { return }
        terms = found
    }

    private func suggest() async {
        guard !search.isEmpty else { return suggestions = [] }
        try? await Task.sleep(for: .milliseconds(80))
        guard !Task.isCancelled, let store = indexer.store else { return }
        let (search, terms) = (search, terms)
        let found = await Task.detached { store.suggestions(for: search, from: terms) }.value
        guard !Task.isCancelled else { return }
        suggestions = found
    }
}

private extension SearchTerm.Kind {
    var symbol: String {
        switch self {
        case .album: "rectangle.stack"
        case .place: "mappin.and.ellipse"
        case .label: "magnifyingglass"
        case .date: "calendar"
        case .type: "photo"
        }
    }

    var name: String {
        switch self {
        case .album: "album"
        case .place: "place"
        case .label: "in the photo"
        case .date: "date"
        case .type: "photo type"
        }
    }
}

private struct Thumbnail: View {
    let id: String
    @State private var image: UIImage?

    var body: some View {
        Color(.secondarySystemBackground)
            .aspectRatio(1, contentMode: .fit)
            .overlay { if let image { Image(uiImage: image).resizable().scaledToFill() } }
            .clipped()
            .contentShape(.rect)
            .task(id: id) {
                guard let asset = PhotoLoader.asset(id) else { return }
                image = await PhotoLoader.image(asset, pixels: CGSize(width: 360, height: 360), fill: true)
            }
    }
}

private struct PhotoViewer: View {
    let id: String
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var isMissing = false

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                } else if isMissing {
                    ContentUnavailableView("This photo isn’t available", systemImage: "photo")
                } else {
                    ProgressView()
                }
            }
            .toolbar { Button("Done") { dismiss() } }
        }
        .preferredColorScheme(.dark)
        .task {
            if let asset = PhotoLoader.asset(id) {
                image = await PhotoLoader.image(asset, pixels: CGSize(width: 2400, height: 2400), fill: false, timeout: 20)
            }
            isMissing = image == nil
        }
    }
}

private struct WidgetHelp: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Add the widget") {
                    Text("Touch and hold an empty part of the Home Screen.")
                    Text("Tap Edit, then Add Widget, and choose Phwoto.")
                }
                Section("Choose which photos it shows") {
                    Text("Touch and hold the widget, then tap Edit Widget.")
                    Text("Type a search, or leave it empty to cycle through every photo. Try the search in this app first to see what matches.")
                }
            }
            .navigationTitle("Widget")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .presentationDetents([.medium, .large])
    }
}
