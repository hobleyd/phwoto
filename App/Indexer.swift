import BackgroundTasks
import CoreLocation
import CoreML
import Photos
import UIKit
import Vision
import WidgetKit

/// Keeps the shared index in step with the photo library.
@MainActor @Observable
final class Indexer: NSObject, PHPhotoLibraryChangeObserver {
    static let shared = Indexer()
    nonisolated static let taskID = "au.com.sharpblue.phwoto.index"

    let store = PhotoStore(url: PhotoStore.sharedURL, create: true)
    private(set) var access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    private(set) var total = 0
    private(set) var unlabelled = 0
    private(set) var isRunning = false
    /// Goes up whenever search results may have changed.
    private(set) var revision = 0

    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var placeWork: Task<Void, Never>?
    @ObservationIgnored private var libraryChanged = false
    @ObservationIgnored private var isObserving = false

    var hasAccess: Bool { access == .authorized || access == .limited }

    func requestAccess() async {
        access = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        start()
    }

    /// Safe to call at any time; does nothing if a scan is already running.
    func start() {
        access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard hasAccess, let store else { return }
        if !isObserving {
            isObserving = true
            PHPhotoLibrary.shared().register(self)
        }
        guard work == nil else { return }
        isRunning = true
        work = Task {
            await scan(store)
            isRunning = false
            work = nil
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    func stop() {
        work?.cancel()
        placeWork?.cancel()
    }

    nonisolated func photoLibraryDidChange(_ change: PHChange) {
        Task { @MainActor in
            self.libraryChanged = true
            self.start()
        }
    }

    private func scan(_ store: PhotoStore) async {
        await syncLibrary(store)
        var lastSync = ContinuousClock.now
        while !Task.isCancelled {
            let labelled = await Self.labelBatch(store)
            refreshCounts(store)
            // iCloud can report changes constantly, so labelling always gets most of the time.
            if libraryChanged, labelled == 0 || lastSync.duration(to: .now) > .seconds(60) {
                await syncLibrary(store)
                lastSync = .now
            } else if labelled == 0 {
                break
            }
        }
    }

    private func syncLibrary(_ store: PhotoStore) async {
        libraryChanged = false
        await Task.detached(priority: .userInitiated) {
            let library = Self.readLibrary()
            store.replaceLibrary(with: library.photos, albums: library.albums)
        }.value
        refreshCounts(store)
        // All-photos widgets can work from here on; searches improve as labels arrive.
        WidgetCenter.shared.reloadAllTimelines()

        // Place lookups are slow, so labelling never waits for them.
        if placeWork == nil {
            placeWork = Task {
                await Self.namePlaces(store)
                placeWork = nil
                refreshCounts(store)
            }
        }
    }

    private func refreshCounts(_ store: PhotoStore) {
        total = store.count()
        unlabelled = store.unlabelledCount()
        revision += 1
    }

    // MARK: Reading the library

    nonisolated private static func readLibrary() -> (photos: [PhotoRecord], albums: Set<String>) {
        var albums: [String: [String]] = [:]
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil).enumerateObjects { album, _, _ in
            guard let title = album.localizedTitle else { return }
            PHAsset.fetchAssets(in: album, options: nil).enumerateObjects { asset, _, _ in
                albums[asset.localIdentifier, default: []].append(title)
            }
        }

        let dateWords = DateFormatter()
        dateWords.dateFormat = "yyyy MMMM"
        var records: [PhotoRecord] = []
        PHAsset.fetchAssets(with: .image, options: nil).enumerateObjects { asset, _, _ in
            var words = albums[asset.localIdentifier]?.sorted() ?? []
            if let date = asset.creationDate { words.append(dateWords.string(from: date)) }
            if asset.isFavorite { words.append("favourite favorite") }
            let kinds: [(PHAssetMediaSubtype, String)] = [
                (.photoScreenshot, "screenshot"), (.photoPanorama, "panorama"),
                (.photoLive, "live"), (.photoDepthEffect, "portrait"),
            ]
            words += kinds.filter { asset.mediaSubtypes.contains($0.0) }.map(\.1)

            // Roughly 2 km squares, so nearby photos share one place lookup.
            let cell = asset.location.map {
                String(format: "%.2f,%.2f", ($0.coordinate.latitude * 50).rounded() / 50, ($0.coordinate.longitude * 50).rounded() / 50)
            }
            records.append(PhotoRecord(id: asset.localIdentifier, created: asset.creationDate,
                                       keywords: words.joined(separator: " "),
                                       isScreenshot: asset.mediaSubtypes.contains(.photoScreenshot), cell: cell))
        }
        return (records, Set(albums.values.joined()))
    }

    // MARK: Labelling

    /// Returns how many photos were dealt with: 0 when there are none left, or labelling isn't working at the moment.
    nonisolated private static func labelBatch(_ store: PhotoStore) async -> Int {
        let ids = store.unlabelled(limit: 24)
        var results: [(id: String, labels: [String]?)] = []
        await withTaskGroup(of: (String, [String]?).self) { group in
            var remaining = ids.makeIterator()
            func addNext() {
                guard !Task.isCancelled, let id = remaining.next() else { return }
                group.addTask { (id, await labels(id)) }
            }
            for _ in 0..<4 { addNext() }
            for await result in group {
                results.append((result.0, result.1))
                addNext()
            }
        }
        // If every photo failed, leave them all for next time. Otherwise the odd failure is that photo's fault.
        guard results.contains(where: { $0.labels != nil }) else { return 0 }
        store.setLabels(results.map { ($0.id, $0.labels ?? []) })
        return results.count
    }

    /// Uses the small preview already on the device, so scanning never downloads from iCloud.
    /// Returns nil if the photo couldn't be read or labelled.
    nonisolated private static func labels(_ id: String) async -> [String]? {
        guard let asset = PhotoLoader.asset(id),
              let image = await PhotoLoader.image(asset, pixels: CGSize(width: 360, height: 360), fill: false, network: false),
              let cgImage = image.cgImage else { return nil }
        // Vision blocks its thread, which must not be one of Swift concurrency's few.
        return await withCheckedContinuation { continuation in
            visionQueue.async { continuation.resume(returning: classify(cgImage)) }
        }
    }

    nonisolated private static let visionQueue = DispatchQueue(label: "phwoto.vision", qos: .userInitiated, attributes: .concurrent)

    nonisolated private static func classify(_ image: CGImage) -> [String]? {
        let request = VNClassifyImageRequest()
        #if targetEnvironment(simulator)
        // The simulator has no Neural Engine, and its GPU can't run this model.
        if let cpu = MLComputeDevice.allComputeDevices.first(where: { if case .cpu = $0 { true } else { false } }) {
            request.setComputeDevice(cpu, for: .main)
        }
        #endif
        do {
            try VNImageRequestHandler(cgImage: image, orientation: .up).perform([request])
        } catch {
            NSLog("Phwoto labelling: %@", "\(error)")
            return nil
        }
        return (request.results ?? [])
            .filter { $0.confidence >= 0.3 || $0.hasMinimumRecall(0.01, forPrecision: 0.9) }
            .map { $0.identifier.replacingOccurrences(of: "_", with: " ") }
    }

    // MARK: Places

    /// Apple limits how fast places can be looked up, so this goes slowly and picks up next time if refused.
    nonisolated private static func namePlaces(_ store: PhotoStore) async {
        let geocoder = CLGeocoder()
        for cell in store.unnamedCells() {
            let parts = cell.split(separator: ",").compactMap { Double($0) }
            guard !Task.isCancelled, parts.count == 2 else { return }
            do {
                let place = try await geocoder.reverseGeocodeLocation(CLLocation(latitude: parts[0], longitude: parts[1])).first
                let names = [place?.subLocality, place?.locality, place?.administrativeArea, place?.country]
                store.setPlace(names.compactMap { $0 }.joined(separator: ", "), cell: cell)
            } catch let error as CLError where error.code == .geocodeFoundNoResult {
                store.setPlace("", cell: cell)
            } catch {
                return
            }
            try? await Task.sleep(for: .seconds(1.5))
        }
    }

    // MARK: Background

    /// Must be called before the app finishes launching.
    nonisolated static func registerBackgroundTask() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskID, using: nil) { task in
            scheduleBackgroundTask()
            task.expirationHandler = { Task { @MainActor in shared.stop() } }
            Task { @MainActor in
                shared.start()
                await shared.work?.value
                task.setTaskCompleted(success: true)
            }
        }
    }

    nonisolated static func scheduleBackgroundTask() {
        let request = BGProcessingTaskRequest(identifier: taskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 60 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
}
