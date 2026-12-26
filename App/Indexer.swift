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
    @ObservationIgnored private var libraryChanged = false
    @ObservationIgnored private var isObserving = false

    var hasAccess: Bool { access == .authorized || access == .limited }

    func requestAccess() async {
        access = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        start()
    }

    func start() {
        access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard hasAccess, let store else { return }
        if !isObserving {
            isObserving = true
            PHPhotoLibrary.shared().register(self)
        }
        guard work == nil else {
            libraryChanged = true
            return
        }
        isRunning = true
        work = Task {
            repeat {
                libraryChanged = false
                await update(store)
            } while libraryChanged && !Task.isCancelled
            isRunning = false
            work = nil
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    func stop() { work?.cancel() }

    nonisolated func photoLibraryDidChange(_ change: PHChange) {
        Task { @MainActor in self.start() }
    }

    private func update(_ store: PhotoStore) async {
        await Task.detached(priority: .userInitiated) { store.replaceLibrary(with: Self.readLibrary()) }.value
        refreshCounts(store)
        // All-photos widgets can work from here on; searches improve as labels arrive.
        WidgetCenter.shared.reloadAllTimelines()

        async let places: Void = Self.namePlaces(store)
        while !Task.isCancelled, !libraryChanged {
            let labelled = await Self.labelBatch(store)
            if labelled == 0 { break }
            refreshCounts(store)
        }
        await places
        refreshCounts(store)
    }

    private func refreshCounts(_ store: PhotoStore) {
        total = store.count()
        unlabelled = store.unlabelledCount()
        revision += 1
    }

    // MARK: Reading the library

    nonisolated private static func readLibrary() -> [PhotoRecord] {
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
        return records
    }

    // MARK: Labelling

    nonisolated private static func labelBatch(_ store: PhotoStore) async -> Int {
        let ids = store.unlabelled(limit: 24)
        var results: [(id: String, labels: [String])] = []
        await withTaskGroup(of: (String, [String]).self) { group in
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
        store.setLabels(results)
        return results.count
    }

    /// Uses the small preview already on the device, so scanning never downloads from iCloud.
    nonisolated private static func labels(_ id: String) async -> [String] {
        guard let asset = PhotoLoader.asset(id),
              let image = await PhotoLoader.image(asset, pixels: CGSize(width: 360, height: 360), fill: false, network: false),
              let cgImage = image.cgImage else { return [] }
        let request = VNClassifyImageRequest()
        #if targetEnvironment(simulator)
        // The simulator has no Neural Engine, and its GPU can't run this model.
        if let cpu = MLComputeDevice.allComputeDevices.first(where: { if case .cpu = $0 { true } else { false } }) {
            request.setComputeDevice(cpu, for: .main)
        }
        #endif
        do {
            try VNImageRequestHandler(cgImage: cgImage, orientation: .up).perform([request])
        } catch {
            NSLog("Phwoto labelling: %@", "\(error)")
        }
        return (request.results ?? [])
            .filter { $0.hasMinimumRecall(0.01, forPrecision: 0.9) }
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
                store.setPlace(names.compactMap { $0 }.joined(separator: " "), cell: cell)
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
