#if os(iOS)
import FrameStationAnalysis
import FrameStationAPI
import FrameStationKit
import Foundation
import Observation
import UIKit

/// Works through this person's own library a thumbnail at a time, with Vision
/// on the phone, and sends what it recognized to their NAS.
///
/// Never in a hurry, and never in the way:
/// - only their own personal library;
/// - only on Wi-Fi, in Low Power Mode never, and not while the phone runs warm;
/// - only while the app is open, or in a window iOS gives it while the device
///   charges (`CurationScheduler`). It stops when the app is backgrounded and
///   picks up where it left off next time, since the NAS keeps track of what
///   has been analyzed.
///
/// What leaves the phone is labels, scores and counts. The thumbnail is looked
/// at here and discarded. See ARCHITECTURE.md, "Curated albums".
///
/// Once that's caught up, and only for someone with People on, the photos the
/// NAS calls a birthday are read for the age written in them, a few at a time
/// (`readWriting`). Whole numbers leave the phone, never the writing.
///
/// Screenshots take turns with the photos, a batch of each. With or without
/// People, only the name of the app a post came from, if any, leaves the phone.
///
/// Nothing about what a photo showed is logged. The diagnostics export gets
/// counts and durations only, because that file gets shared.
@Observable
@MainActor
final class CurationRunner {
    enum State: Equatable {
        case idle
        case analyzing
        /// Held back by something outside the app, said in words.
        case waiting(String)
        case finished
        case off
        /// This device's iOS predates the Vision requests the analyzer uses.
        case unsupported
    }

    private(set) var state: State = .idle
    private(set) var status: CurationStatus?

    private weak var session: AppSession?
    private let connection: ConnectionMonitor
    /// True while a backup is uploading, which outranks this: getting photos
    /// onto the NAS is the app's first job, and both lean on the same Wi-Fi and
    /// the same J4125.
    private let isBackingUp: @MainActor () -> Bool
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The pass `stop()` last cut off, which may still be winding up.
    @ObservationIgnored private var stopped: Task<Void, Never>?
    /// Photos Vision failed on since the app was opened.
    @ObservationIgnored private var unseen: Set<UUID> = []
    /// Screenshots and birthday photos whose writing it failed on. Kept apart,
    /// so trouble reading text never holds up the photos.
    @ObservationIgnored private var unreadable: Set<UUID> = []
    /// Photos Vision couldn't read in the background, left for the open app.
    /// See `look`.
    @ObservationIgnored private var passedOver: Set<UUID> = []
    /// How many of those came one after another.
    @ObservationIgnored private var misses = 0

    /// Photos per round trip: few enough that stopping halfway wastes little,
    /// enough that the round trips don't dominate.
    private static let batchSize = 24
    /// Thumbnails fetched at once while the previous ones are analyzed.
    private static let fetchLanes = 4
    /// Birthday photos read per round trip. Each is a full-screen copy, which
    /// the NAS may have to make first, so they go one at a time and few to a
    /// batch.
    private static let readingBatchSize = 8
    /// Batches of photos between looks for screenshots, once there were none to
    /// read. Most libraries have few, and each look is a request.
    private static let screenshotRest = 10
    /// Pictures of either kind Vision may fail on before the trouble is
    /// Vision's, not theirs, and the rest wait for the app's next launch.
    private static let maxUnreadable = 100
    /// Failures in a row in the background before the trouble is being there,
    /// not the photos, and the window is given back.
    private static let maxMisses = 3
    /// Held back before the first photo, so opening the app is about the grid
    /// someone came to look at, not about this.
    private static let settleDelay: Duration = .seconds(3)
    /// How often a held-back pass looks again while the app stays open.
    private static let recheckDelay: Duration = .seconds(30)
    /// How often a pass that has caught up looks for photos backup has added
    /// since: one small request, a few times an hour.
    private static let caughtUpDelay: Duration = .seconds(300)

    init(
        session: AppSession, connection: ConnectionMonitor,
        isBackingUp: @escaping @MainActor () -> Bool = { false }
    ) {
        self.session = session
        self.connection = connection
        self.isBackingUp = isBackingUp
    }

    /// Starts a pass unless one is running. Safe to call on every activation.
    ///
    /// Only ever one at a time. After a quick lock and unlock the pass that was
    /// cut off can still be winding up, so the new one waits for it to end.
    func start() {
        guard task == nil else { return }
        let previous = stopped
        task = Task { [weak self] in
            await previous?.value
            await self?.run()
            // A pass that was stopped isn't `task` anymore, and by now another
            // may be. Clearing that one would leave it running with nothing
            // able to stop it, and let a third start beside it.
            if !Task.isCancelled { self?.task = nil }
        }
    }

    /// Stops after the photo in hand. Nothing is lost: what was sent is kept,
    /// and the rest is still waiting next time.
    func stop() {
        if let task {
            task.cancel()
            stopped = task
        }
        task = nil
        if state == .analyzing { state = .idle }
    }

    /// One window from iOS, with the app closed: reads until it has caught up,
    /// is held back or is stopped.
    func runInBackground() async {
        start()
        await task?.value
    }

    /// Books the next window, for when the app is put away or a window ends.
    func bookWindow() {
        switch state {
        case .off, .unsupported: CurationScheduler.cancel()
        case .finished: CurationScheduler.schedule(caughtUp: true)
        case .idle, .analyzing, .waiting: CurationScheduler.schedule(caughtUp: false)
        }
    }

    private var inBackground: Bool { UIApplication.shared.applicationState == .background }

    /// What Vision makes of one picture, or nil if it failed twice. Now and
    /// then it fails a picture it reads a moment later.
    ///
    /// A nil is never sent as an answer. What's sent is final, and "shows
    /// nothing" would keep a photo out of search for good, or a post out of
    /// Social Media. It's left unread and passed over until the app's next
    /// launch.
    @available(iOS 18.0, *)
    private func look<Answer: Sendable>(
        _ read: @escaping @Sendable (PhotoAnalyzer) async throws -> Answer
    ) async -> Answer? {
        let analyzer = PhotoAnalyzer(inBackground: inBackground)
        return await Task.detached(priority: .utility) {
            if let answer = try? await read(analyzer) { return answer }
            try? await Task.sleep(for: .milliseconds(500))
            return try? await read(analyzer)
        }.value
    }

    private func passOver(_ id: UUID) {
        passedOver.insert(id)
        misses += 1
    }

    /// Settings and progress, re-read for the settings screen, which asks again
    /// while it's open. A request that fails leaves the last answer standing,
    /// so the bars don't come and go with the connection.
    func refreshStatus() async {
        guard let client = session?.client else { return }
        guard let latest = try? await client.curationStatus() else { return }
        status = latest
        if status?.settings.enabled == false {
            state = .off
        } else if state == .off {
            state = .idle
        }
    }

    /// Why a pass shouldn't run now, in words for the settings screen.
    private var holdBack: String? {
        let info = ProcessInfo.processInfo
        if info.isLowPowerModeEnabled { return "Waiting while Low Power Mode is on" }
        if info.thermalState == .serious || info.thermalState == .critical {
            return "Waiting for this device to cool down"
        }
        // The thumbnails are downloads. A whole library's worth is hundreds of
        // megabytes, and none of it is urgent. Until the path has reported,
        // `isMetered` is only a guess.
        if connection.isMetered || !connection.hasReportedPath { return "Waiting for Wi-Fi" }
        if isBackingUp() { return "Waiting for backup to finish" }
        return nil
    }

    /// Says the NAS can't be reached, unless the request failed because
    /// `stop()` cut it off. That's the screen locking, not the NAS, and the
    /// message would be there when the app is opened again.
    private func noteUnreachable() {
        guard !Task.isCancelled else { return }
        state = .waiting("Can't reach your NAS")
    }

    private func run() async {
        guard #available(iOS 18.0, *) else {
            state = .unsupported
            return
        }
        guard let session, let client = session.client, let space = session.personalSpace else {
            return
        }
        try? await Task.sleep(for: Self.settleDelay)
        guard !Task.isCancelled else { return }

        do {
            status = try await client.curationStatus()
        } catch {
            // A NAS that predates curation answers 404, and one that can't be
            // reached answers nothing. Either way there's nothing to do yet.
            state = .idle
            return
        }
        guard status?.settings.enabled == true else {
            state = .off
            return
        }

        misses = 0
        // Time spent fetching and analyzing, not waiting, so the figure in
        // the diagnostics log means something.
        var busy: TimeInterval = 0
        var sent = 0
        var reading: TimeInterval = 0
        var read = 0
        var screenshots = 0
        var screening: TimeInterval = 0
        /// Photo batches still to go before screenshots get another turn.
        var resting = 0
        func readScreenshots() async -> Reading {
            let started = Date()
            let result = await readSocial(spaceID: space.id, client: client)
            if case .read(let count) = result {
                screenshots += count
                screening += Date().timeIntervalSince(started)
            }
            return result
        }
        pass: while !Task.isCancelled {
            if !inBackground {
                passedOver = []
                misses = 0
            }
            if misses >= Self.maxMisses {
                Diagnostics.shared.log(.measurement, "Curation: couldn't read photos in the background; left for the open app")
                break
            }
            // Looked at again while the app stays open, so a backup finishing
            // or the phone cooling down picks this up without anyone having to
            // leave and come back. Backgrounding cancels the wait.
            if let reason = holdBack {
                state = .waiting(reason)
                // A backup is over in time. Nothing else is worth keeping the
                // device awake for.
                if inBackground, !isBackingUp() { break }
                try? await Task.sleep(for: Self.recheckDelay)
                continue
            }
            let page: PendingAnalysisResponse
            do {
                page = try await client.pendingAnalysis(
                    spaceID: space.id,
                    analysisVersion: PhotoAnalyzer.analysisVersion,
                    limit: Self.batchSize + passedOver.count + unseen.count
                )
            } catch {
                noteUnreachable()
                break
            }
            // Caught up. Then the birthday photos' writing and what's left of
            // the screenshots, a batch at a time, with the library looked at
            // again between batches in case backup has added photos. Photos
            // keep arriving while the app is open, so once all three are done,
            // look again now and then rather than stopping. In the background
            // that's the end of it: the next window is the next look.
            let items = unseen.count >= Self.maxUnreadable ? [] : Array(page.items.filter {
                !passedOver.contains($0.assetID) && !unseen.contains($0.assetID)
            }.prefix(Self.batchSize))
            guard !items.isEmpty else {
                let started = Date()
                switch await readWriting(spaceID: space.id, client: client) {
                case .read(let count):
                    read += count
                    reading += Date().timeIntervalSince(started)
                case .caughtUp:
                    switch await readScreenshots() {
                    case .read:
                        break
                    case .caughtUp:
                        state = .finished
                        if inBackground { break pass }
                        try? await Task.sleep(for: Self.caughtUpDelay)
                    case .stopped:
                        break
                    case .unreachable:
                        noteUnreachable()
                        break pass
                    }
                case .stopped:
                    break
                case .unreachable:
                    noteUnreachable()
                    break pass
                }
                continue
            }
            state = .analyzing
            let batchStarted = Date()

            guard let thumbnails = await fetchThumbnails(items, client: client) else {
                noteUnreachable()
                break
            }
            var observations: [AssetObservation] = []
            var failed = 0
            for item in items {
                if Task.isCancelled { break pass }
                // Something came up mid-batch. The rest of it is offered again,
                // so drop it and wait at the top like any other hold.
                if holdBack != nil { continue pass }
                // A photo whose thumbnail is gone, or is too damaged to be a
                // picture, is reported as showing nothing: it would be offered
                // forever, and the library never be finished. One Vision can't
                // read is left unread. Never sent anywhere else to be read
                // instead.
                var seen = PhotoAnalyzer.Observation.nothing
                if let data = thumbnails.data[item.assetID], PhotoAnalyzer.isPicture(data) {
                    guard let looked = await look({ try await $0.analyze(imageData: data) }) else {
                        // Cut off by the app leaving the screen, it's no failure.
                        if Task.isCancelled || holdBack != nil { continue pass }
                        if inBackground {
                            passOver(item.assetID)
                            if misses >= Self.maxMisses { break }
                        } else {
                            unseen.insert(item.assetID)
                            failed += 1
                        }
                        continue
                    }
                    seen = looked
                    misses = 0
                }
                observations.append(AssetObservation(
                    assetID: item.assetID,
                    labels: seen.labels.map { ObservedLabel(id: $0.id, confidence: $0.confidence) },
                    aesthetic: seen.aesthetic,
                    isUtility: seen.isUtility,
                    peopleCount: seen.peopleCount,
                    animalCount: seen.animalCount
                ))
            }
            if failed > 0 {
                Diagnostics.shared.log(.measurement, "Curation: \(failed) photos couldn't be read; left for later")
            }
            guard !observations.isEmpty else { continue }

            do {
                let response = try await client.submitObservations(
                    spaceID: space.id,
                    SubmitObservationsRequest(
                        analysisVersion: PhotoAnalyzer.analysisVersion,
                        modelVersion: PhotoAnalyzer.modelVersion,
                        observations: observations
                    )
                )
                sent += response.accepted
                busy += Date().timeIntervalSince(batchStarted)
                if let current = status {
                    status = CurationStatus(
                        settings: current.settings,
                        analyzed: min(current.total, current.analyzed + response.accepted),
                        total: current.total,
                        nas: current.nas
                    )
                }
                // Nothing kept means curation was turned off on another device
                // since this pass began, or nothing here was new. Either way,
                // asking again would only get the same photos back.
                if response.accepted == 0 { break }
            } catch {
                noteUnreachable()
                break
            }

            // The screenshots' turn: the newest unread among the photos done
            // so far. Left until the whole library was done, Social Media
            // stayed missing from one of 40,000, nearly all of it screenshots
            // (2026-12-30).
            //
            // Trouble here never ends the pass, as it does above. The photos
            // go on without it, and find out for themselves if the NAS is gone.
            if resting > 0 {
                resting -= 1
                continue
            }
            switch await readScreenshots() {
            case .read, .stopped:
                break
            case .caughtUp, .unreachable:
                resting = Self.screenshotRest
            }
        }

        if state == .analyzing { state = .idle }
        // What held back a window overnight is stale by the time anyone looks.
        if inBackground, case .waiting = state { state = .idle }
        if sent > 0 {
            Diagnostics.shared.log(
                .measurement,
                "Curation: analyzed \(sent) photos in \(Int(busy.rounded())) s"
                    + " (\(Int((busy / Double(sent) * 1000).rounded())) ms each)"
            )
        }
        // A count and a duration. Never what any photo said.
        if screenshots > 0 {
            Diagnostics.shared.log(
                .measurement,
                "Curation: read \(screenshots) screenshots in \(Int(screening.rounded())) s"
            )
        }
        if read > 0 {
            Diagnostics.shared.log(
                .measurement,
                "Curation: read the writing in \(read) photos in \(Int(reading.rounded())) s"
            )
        }
    }

    private enum Reading {
        /// Read this many and sent them.
        case read(Int)
        /// Nothing left to read, or a NAS from before reading.
        case caughtUp
        /// Stopped, or held back, mid-batch. The batch is offered again.
        case stopped
        case unreachable
    }

    /// One batch of the photos the NAS calls a birthday, read for the age
    /// written in them (`PhotoAnalyzer.readNumbers`), and the numbers sent.
    ///
    /// Each is read from its full-screen copy, since a thumbnail is too small
    /// for a lone "2" candle, one at a time. The NAS lists none for someone
    /// without People. A photo gone since it was listed is sent as saying
    /// nothing; one the NAS can't make a copy of just now, as while it
    /// restarts, waits for a later batch, and one Vision can't read for the
    /// app's next launch. Never sent anywhere else to be read instead.
    @available(iOS 18.0, *)
    private func readWriting(
        spaceID: UUID, client: FrameStationClient
    ) async -> Reading {
        guard unreadable.count < Self.maxUnreadable else { return .caughtUp }
        let page: PendingAnalysisResponse?
        do {
            page = try await client.pendingWriting(
                spaceID: spaceID, readingVersion: PhotoAnalyzer.readingVersion,
                limit: Self.readingBatchSize + unreadable.count
            )
        } catch {
            return .unreachable
        }
        let items = (page?.items ?? []).filter { !unreadable.contains($0.assetID) }.prefix(Self.readingBatchSize)
        guard !items.isEmpty else { return .caughtUp }
        state = .analyzing

        var photos: [WrittenNumbers] = []
        var failed = 0
        for item in items {
            if Task.isCancelled || holdBack != nil { return .stopped }
            let data: Data
            do {
                data = try await client.previewData(assetID: item.assetID)
            } catch FrameStationClientError.http(status: let status, reason: _) where status == 404 || status == 410 {
                photos.append(WrittenNumbers(assetID: item.assetID, numbers: []))
                continue
            } catch FrameStationClientError.http(status: _, reason: _) {
                continue
            } catch {
                return .unreachable
            }
            guard let numbers = await look({ try await $0.readNumbers(imageData: data) }) else {
                if Task.isCancelled || holdBack != nil { return .stopped }
                // In the background the trouble may be iOS holding something
                // back, so the open app still gets its turn.
                if !inBackground {
                    unreadable.insert(item.assetID)
                    failed += 1
                }
                continue
            }
            photos.append(WrittenNumbers(assetID: item.assetID, numbers: numbers))
        }
        if failed > 0 {
            Diagnostics.shared.log(.measurement, "Curation: \(failed) birthday photos couldn't be read; left for later")
        }
        // With all of them unreadable, the ones behind them are next.
        guard !photos.isEmpty else { return failed > 0 ? .read(0) : .caughtUp }

        do {
            let response = try await client.submitWriting(
                spaceID: spaceID,
                SubmitWrittenNumbersRequest(readingVersion: PhotoAnalyzer.readingVersion, photos: photos)
            )
            // Nothing kept means People or curation went off since the list
            // was made: asking again would only get the same photos back.
            return response.accepted == 0 ? .caughtUp : .read(response.accepted)
        } catch {
            return .unreachable
        }
    }

    /// A preview makes work and a permanent file on the NAS. Most screenshots
    /// can be decided from the thumbnail it already has.
    @available(iOS 18.0, *)
    private func readSocial(
        spaceID: UUID, client: FrameStationClient
    ) async -> Reading {
        guard !Task.isCancelled, holdBack == nil else { return .stopped }
        let version = PhotoAnalyzer.socialReadingVersion
        do {
            // The unreadable ones are still offered, newest first, so ask past
            // them.
            guard unreadable.count < Self.maxUnreadable, let page = try await client.pendingSocial(
                spaceID: spaceID, readingVersion: version, limit: Self.batchSize + unreadable.count + passedOver.count
            ) else { return .caughtUp }
            let items = Array(page.items.filter {
                !unreadable.contains($0.assetID) && !passedOver.contains($0.assetID)
            }.prefix(Self.batchSize))
            guard !items.isEmpty else { return .caughtUp }
            guard !Task.isCancelled, holdBack == nil else { return .stopped }
            state = .analyzing
            guard let thumbnails = await fetchThumbnails(
                items, client: client, skipTemporaryFailures: true
            ) else { return .unreachable }

            var photos: [SocialReading] = []
            var failed = 0
            for item in items {
                guard !Task.isCancelled, holdBack == nil else { return .stopped }
                if thumbnails.retry.contains(item.assetID) { continue }
                var result: PhotoAnalyzer.SocialResult? = .notSocial
                if let data = thumbnails.data[item.assetID] {
                    result = await look { try await $0.readSocial(imageData: data) }
                    if result == .unsure {
                        guard !Task.isCancelled, holdBack == nil else { return .stopped }
                        do {
                            let preview = try await client.previewData(assetID: item.assetID)
                            guard !Task.isCancelled, holdBack == nil else { return .stopped }
                            result = await look { try await $0.readSocial(imageData: preview) }
                        } catch FrameStationClientError.http(status: let status, reason: _) {
                            if status != 404 && status != 410 { continue }
                        }
                    }
                }
                guard let result else {
                    // Cut off by the app leaving the screen, it's no failure.
                    guard !Task.isCancelled, holdBack == nil else { return .stopped }
                    if inBackground {
                        passOver(item.assetID)
                        if misses >= Self.maxMisses { return .stopped }
                        continue
                    }
                    unreadable.insert(item.assetID)
                    failed += 1
                    continue
                }
                misses = 0
                let platform: String?
                if case .post(let app) = result { platform = app.rawValue } else { platform = nil }
                photos.append(SocialReading(assetID: item.assetID, platform: platform))
            }
            guard !Task.isCancelled, holdBack == nil else { return .stopped }
            if failed > 0 {
                Diagnostics.shared.log(.measurement, "Curation: \(failed) screenshots couldn't be read; left for later")
            }
            // With all of them unreadable, the ones behind them are next.
            guard !photos.isEmpty else { return failed > 0 ? .read(0) : .caughtUp }
            let response = try await client.submitSocial(
                spaceID: spaceID, SubmitSocialReadingsRequest(readingVersion: version, photos: photos)
            )
            return response.accepted == 0 ? .caughtUp : .read(response.accepted)
        } catch {
            return .unreachable
        }
    }

    private enum FetchFailure { case temporary, unreachable }

    private struct Thumbnails {
        var data: [UUID: Data] = [:]
        var retry: Set<UUID> = []
    }

    /// The batch's thumbnails, a few at a time. A thumbnail the NAS no longer
    /// has is simply missing from the answer. Nil when the NAS couldn't be
    /// reached at all, which ends the pass rather than reporting a batch of
    /// photos as showing nothing.
    private func fetchThumbnails(
        _ items: [PendingAnalysisItem], client: FrameStationClient, skipTemporaryFailures: Bool = false
    ) async -> Thumbnails? {
        await withTaskGroup(of: (UUID, Data?, FetchFailure?).self) { group in
            var results = Thumbnails()
            var unreachable = false
            var next = items.makeIterator()
            func add(_ item: PendingAnalysisItem) {
                group.addTask {
                    do {
                        let data = try await client.thumbnailData(
                            assetID: item.assetID, size: 512, version: item.thumbVersion
                        )
                        return (item.assetID, data, nil)
                    } catch FrameStationClientError.http(status: let status, reason: _)
                        where status == 404 || status == 410 {
                        return (item.assetID, nil, nil)
                    } catch FrameStationClientError.http(status: _, reason: _) {
                        return (item.assetID, nil, .temporary)
                    } catch {
                        return (item.assetID, nil, .unreachable)
                    }
                }
            }
            for _ in 0..<Self.fetchLanes {
                if let item = next.next() { add(item) }
            }
            while let (id, data, failed) = await group.next() {
                if let data { results.data[id] = data }
                if failed == .temporary && skipTemporaryFailures {
                    results.retry.insert(id)
                } else if failed != nil {
                    unreachable = true
                }
                if !Task.isCancelled, !unreachable, let item = next.next() { add(item) }
            }
            return unreachable ? nil : results
        }
    }
}
#endif
