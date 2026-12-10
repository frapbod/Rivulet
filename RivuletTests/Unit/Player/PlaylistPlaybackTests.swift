// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Copyright (C) 2025-2026 Bain Gurley
//
//  PlaylistPlaybackTests.swift
//  RivuletTests
//

import Combine
import XCTest
@testable import Rivulet

/// The player walking a playlist: next entry, end of list, resume points. Provider
/// path, so nothing touches a server; a stream with no URL fails its start fast.
@MainActor
final class PlaylistPlaybackTests: XCTestCase {
    private let pid = "jellyfin:srv"

    private actor Gate {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if opened { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func open() {
            opened = true
            waiters.forEach { $0.resume() }
            waiters.removeAll()
        }
    }

    private final class HeldStopReporter: Rivulet.ProgressReporter, @unchecked Sendable {
        let gate: Gate
        let entered: XCTestExpectation
        init(gate: Gate, entered: XCTestExpectation) { self.gate = gate; self.entered = entered }
        func start(position: TimeInterval) async throws {}
        func progress(position: TimeInterval) async {}
        func paused(at position: TimeInterval) async {}
        func stopped(at position: TimeInterval) async { entered.fulfill(); await gate.wait() }
    }

    private func item(_ id: String, kind: MediaKind = .movie, season: Int? = nil, number: Int? = nil,
                      offset: TimeInterval = 0) -> MediaItem {
        MediaItem(
            ref: MediaItemRef(providerID: pid, itemID: id), kind: kind, title: id, sortTitle: nil,
            overview: nil, year: 2016, runtime: 100,
            parentRef: season.map { MediaItemRef(providerID: pid, itemID: "season\($0)") },
            grandparentRef: kind == .episode ? MediaItemRef(providerID: pid, itemID: "show") : nil,
            episodeNumber: number, seasonNumber: season, childProgress: nil,
            userState: MediaUserState(isPlayed: false, viewOffset: offset, isFavorite: false, lastViewedAt: nil),
            artwork: MediaArtwork(poster: nil, backdrop: nil, thumbnail: nil, logo: nil),
            parentArtwork: nil, grandparentArtwork: nil)
    }

    private func source(url: URL?) -> MediaSource {
        MediaSource(id: "src", container: "mkv", duration: 100, bitrate: nil, fileSize: nil, fileName: "x.mkv",
                    videoResolution: "1080", videoTracks: [], audioTracks: [], subtitleTracks: [],
                    streamKind: .directPlay, streamURL: url)
    }

    private func detail(_ item: MediaItem, url: URL? = nil) -> MediaItemDetail {
        MediaItemDetail(item: item, tagline: nil, genres: [], studios: [], cast: [], directors: [], writers: [],
                        chapters: [], mediaSources: [source(url: url)], trailerURL: nil, contentRating: nil,
                        nextEpisode: nil, collections: [])
    }

    /// A player on `entries[index]`, with the provider set up so any next entry's start fails fast.
    private func queueVM(_ provider: StubMediaProvider, _ items: [MediaItem], at index: Int,
                         next: MediaItem? = nil, extras: PlaybackExtras = PlaybackExtras()) -> UniversalPlayerViewModel {
        let entries = items.enumerated().map { PlaylistEntry(entryID: "pl\($0.offset)", item: $0.element) }
        let current = items[index]
        let url = URL(string: "http://media.local/\(current.ref.itemID)")!
        let playback = ProviderPlayback(
            provider: provider, item: current, detail: detail(current, url: url),
            stream: StreamInfo(source: source(url: url), playSessionID: "ps1", trackInfoAvailable: true),
            extras: extras)
        let vm = UniversalPlayerViewModel(providerPlayback: playback, startOffset: nil,
                                          playQueue: PlayQueue(entries: entries, startingAt: index))
        vm.reportPlaybackState(.playing)
        if let next { provider.detailResult = detail(next) }
        provider.streamResult = StreamInfo(source: source(url: nil), playSessionID: "ps2", trackInfoAvailable: true)
        return vm
    }

    func test_queue_nextIsQueueEntry_notSeasonEpisode() async {
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        let e1 = item("e1", kind: .episode, season: 1, number: 1)
        provider.childrenByParent["season1"] = [e1, item("e2", kind: .episode, season: 1, number: 2)]
        let vm = queueVM(provider, [e1, item("m2")], at: 0)

        let next = await vm.fetchNextEpisode()
        XCTAssertEqual(next?.ratingKey, "m2")
    }

    func test_queue_fetchNext_hasNoSideEffect() async {
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        let vm = queueVM(provider, [item("m1"), item("m2"), item("m3")], at: 0)

        let first = await vm.fetchNextEpisode()
        let second = await vm.fetchNextEpisode()
        XCTAssertEqual(first?.ratingKey, "m2")
        XCTAssertEqual(second?.ratingKey, "m2")
        XCTAssertEqual(vm.playQueue?.index, 0)
    }

    func test_queue_movieEnd_showsUpNext() async {
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        let m2 = item("m2")
        let vm = queueVM(provider, [item("m1"), m2], at: 0, next: m2)

        await vm.handlePlaybackEnded()
        XCTAssertEqual(vm.postVideoState, .showingEpisodeSummary)
        XCTAssertEqual(vm.nextEpisode?.ratingKey, "m2")
        vm.cancelCountdown()
    }

    func test_immediateEpisodeAdvance_neverPublishesCard() async {
        let defaults = UserDefaults.standard
        let seconds = defaults.object(forKey: AutoplayCountdown.storageKey)
        let mode = defaults.object(forKey: AutoplayCountdown.modeKey)
        let limit = defaults.object(forKey: AutoplayLimit.storageKey)
        defer {
            defaults.set(seconds, forKey: AutoplayCountdown.storageKey)
            defaults.set(mode, forKey: AutoplayCountdown.modeKey)
            defaults.set(limit, forKey: AutoplayLimit.storageKey)
        }
        AutoplayCountdown.set(.immediate)
        defaults.set(0, forKey: AutoplayLimit.storageKey)
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        let e1 = item("e1", kind: .episode, season: 1, number: 1)
        let e2 = item("e2", kind: .episode, season: 1, number: 2)
        let vm = queueVM(provider, [e1, e2], at: 0, next: e2)
        var states: [PostVideoState] = []
        let sink = vm.$postVideoState.sink { states.append($0) }
        await vm.handlePlaybackEnded()
        sink.cancel()
        XCTAssertTrue(states.allSatisfy { $0 == .hidden })
        XCTAssertEqual(vm.metadata.ratingKey, "e2")
        XCTAssertEqual(provider.markedPlayed.count, 1)
    }

    func test_immediateLimit_stopsWithoutShowingCard() async {
        let defaults = UserDefaults.standard
        let seconds = defaults.object(forKey: AutoplayCountdown.storageKey)
        let mode = defaults.object(forKey: AutoplayCountdown.modeKey)
        let limit = defaults.object(forKey: AutoplayLimit.storageKey)
        defer {
            defaults.set(seconds, forKey: AutoplayCountdown.storageKey)
            defaults.set(mode, forKey: AutoplayCountdown.modeKey)
            defaults.set(limit, forKey: AutoplayLimit.storageKey)
        }
        AutoplayCountdown.set(.immediate)
        defaults.set(AutoplayLimit.one.rawValue, forKey: AutoplayLimit.storageKey)
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        let e1 = item("e1", kind: .episode, season: 1, number: 1)
        let e2 = item("e2", kind: .episode, season: 1, number: 2)
        let e3 = item("e3", kind: .episode, season: 1, number: 3)
        let vm = queueVM(provider, [e1, e2, e3], at: 0, next: e2)
        var states: [PostVideoState] = []
        let sink = vm.$postVideoState.sink { states.append($0) }
        await vm.handlePlaybackEnded()
        XCTAssertEqual(vm.metadata.ratingKey, "e2")
        provider.detailResult = detail(e3)
        await vm.handlePlaybackEnded()
        sink.cancel()
        XCTAssertEqual(vm.metadata.ratingKey, "e2")
        XCTAssertTrue(states.allSatisfy { $0 == .hidden })
        // At the limit the boundary ends the episode like a movie: marked then, once.
        XCTAssertEqual(provider.markedPlayed.map(\.itemID), ["e1", "e2"])
        await vm.finishPlayback()
        XCTAssertTrue(vm.shouldDismiss)
        XCTAssertEqual(provider.markedPlayed.map(\.itemID), ["e1", "e2"])
    }

    func test_immediateCreditsWithNoNextMarksAtBoundaryLikeMovie() async {
        immediateDefaults(credits: .upNext)
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        let first = item("e1", kind: .episode, season: 1, number: 1)
        let vm = queueVM(provider, [first], at: 0)
        var states: [PostVideoState] = []
        let sink = vm.$postVideoState.sink { states.append($0) }
        await vm.handlePlaybackEnded()
        XCTAssertEqual(vm.metadata.ratingKey, "e1")
        XCTAssertEqual(provider.markedPlayed.map(\.itemID), ["e1"])
        await vm.finishPlayback()
        sink.cancel()
        XCTAssertTrue(vm.shouldDismiss)
        XCTAssertTrue(states.allSatisfy { $0 == .hidden })
        XCTAssertEqual(provider.markedPlayed.map(\.itemID), ["e1"])
    }

    private func immediateDefaults(credits: CreditsBehavior = .skipButton) {
        let defaults = UserDefaults.standard
        let keys = [AutoplayCountdown.storageKey, AutoplayCountdown.modeKey,
                    AutoplayLimit.storageKey, CreditsBehavior.storageKey]
        let previous = keys.map { defaults.object(forKey: $0) }
        addTeardownBlock {
            for (key, value) in zip(keys, previous) { defaults.set(value, forKey: key) }
        }
        AutoplayCountdown.set(.immediate)
        defaults.set(AutoplayLimit.off.rawValue, forKey: AutoplayLimit.storageKey)
        CreditsBehavior.set(credits)
    }

    func test_immediateMoviePlaylistRetainsCountdown() async {
        immediateDefaults()
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        let next = item("m2")
        let vm = queueVM(provider, [item("m1"), next], at: 0, next: next)
        await vm.handlePlaybackEnded()
        XCTAssertEqual(vm.postVideoState, .showingEpisodeSummary)
        XCTAssertEqual(vm.countdownSeconds, 5)
        vm.cancelCountdown()
    }

    func test_playlistEpisodeDoesNotAdvanceAtCreditsUnlessUpNextSelected() async throws {
        immediateDefaults()
        let credits = PlaybackExtras(markers: [PlaybackMarker(kind: .credits, start: 90, end: 100)])
        for choice in [CreditsBehavior.skipButton, .nothing] {
            CreditsBehavior.set(choice)
            let provider = StubMediaProvider(id: pid, kind: .jellyfin)
            let first = item("e1", kind: .episode, season: 1, number: 1)
            let next = item("e2", kind: .episode, season: 1, number: 2)
            let vm = queueVM(provider, [first, next], at: 0, next: next, extras: credits)
            vm.checkMarkers(at: 90)
            try await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertEqual(vm.metadata.ratingKey, "e1")
            XCTAssertEqual(vm.postVideoState, .hidden)
            XCTAssertTrue(provider.markedPlayed.isEmpty)
        }
    }

    func test_finalCreditsSkipWithNoNextMarksEpisodeOnce() async {
        immediateDefaults()
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        let first = item("e1", kind: .episode, season: 1, number: 1)
        let credits = PlaybackExtras(markers: [PlaybackMarker(kind: .credits, start: 90, end: 100)])
        let vm = queueVM(provider, [first], at: 0, extras: credits)
        vm.checkMarkers(at: 90)
        XCTAssertNotNil(vm.activeMarker)
        await vm.skipActiveMarker()
        XCTAssertEqual(provider.markedPlayed.map(\.itemID), ["e1"])
        XCTAssertTrue(vm.shouldDismiss)
        XCTAssertEqual(vm.postVideoState, .hidden)
        await vm.reportFinalProgress(time: 100, duration: 100)
        XCTAssertEqual(provider.markedPlayed.map(\.itemID), ["e1"])
    }

    func test_finalCreditsSkipAtLimitMarksEpisodeOnce() async {
        immediateDefaults()
        UserDefaults.standard.set(AutoplayLimit.one.rawValue, forKey: AutoplayLimit.storageKey)
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        let first = item("e1", kind: .episode, season: 1, number: 1)
        let second = item("e2", kind: .episode, season: 1, number: 2)
        let third = item("e3", kind: .episode, season: 1, number: 3)
        let credits = PlaybackExtras(markers: [PlaybackMarker(kind: .credits, start: 90, end: 100)])
        provider.extrasResult = credits
        let vm = queueVM(provider, [first, second, third], at: 0, next: second)
        await vm.handlePlaybackEnded()
        XCTAssertEqual(vm.metadata.ratingKey, "e2")
        vm.checkMarkers(at: 90)
        XCTAssertNotNil(vm.activeMarker)
        await vm.skipActiveMarker()
        XCTAssertEqual(provider.markedPlayed.map(\.itemID), ["e1", "e2"])
        XCTAssertTrue(vm.shouldDismiss)
        XCTAssertEqual(vm.postVideoState, .hidden)
        await vm.reportFinalProgress(time: 100, duration: 100)
        XCTAssertEqual(provider.markedPlayed.map(\.itemID), ["e1", "e2"])
    }

    func test_immediateEOFWithoutNextMarksOnlyOnceAfterDismissal() async {
        immediateDefaults()
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        let first = item("e1", kind: .episode, season: 1, number: 1)
        let vm = queueVM(provider, [first], at: 0)
        await vm.finishPlayback()
        XCTAssertTrue(vm.shouldDismiss)
        await vm.reportFinalProgress(time: 100, duration: 100)
        XCTAssertEqual(provider.markedPlayed.map(\.itemID), ["e1"])
    }

    func test_immediateEOFAtLimitMarksOnlyOnceAfterDismissal() async {
        immediateDefaults()
        UserDefaults.standard.set(AutoplayLimit.one.rawValue, forKey: AutoplayLimit.storageKey)
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        let first = item("e1", kind: .episode, season: 1, number: 1)
        let second = item("e2", kind: .episode, season: 1, number: 2)
        let third = item("e3", kind: .episode, season: 1, number: 3)
        let vm = queueVM(provider, [first, second, third], at: 0, next: second)
        await vm.handlePlaybackEnded()
        await vm.finishPlayback()
        XCTAssertTrue(vm.shouldDismiss)
        await vm.reportFinalProgress(time: 100, duration: 100)
        XCTAssertEqual(provider.markedPlayed.map(\.itemID), ["e1", "e2"])
    }

    func test_seekWhileOutgoingStopIsHeldCannotStrandOutgoingSession() async {
        immediateDefaults()
        let gate = Gate()
        let entered = expectation(description: "outgoing stop began")
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        provider.reporter = HeldStopReporter(gate: gate, entered: entered)
        let first = item("e1", kind: .episode, season: 1, number: 1)
        let second = item("e2", kind: .episode, season: 1, number: 2)
        let vm = queueVM(provider, [first, second], at: 0, next: second)
        vm.providerReportTimeout = .seconds(5)
        let transition = Task { await vm.handlePlaybackEnded() }
        await fulfillment(of: [entered], timeout: 2)
        // Once stop is sent, the item has already switched; the seek cannot
        // cancel a transition and leave e1 playing without its reporter.
        XCTAssertEqual(vm.metadata.ratingKey, "e2")
        await vm.seek(to: 20)
        await gate.open()
        await transition.value
        XCTAssertEqual(vm.metadata.ratingKey, "e2")
        XCTAssertEqual(provider.markedPlayed.map(\.itemID), ["e1"])
    }

    func test_pauseDuringImmediateMetadataLookupDoesNotAdvance() async throws {
        immediateDefaults(credits: .upNext)
        let gate = Gate()
        let entered = expectation(description: "current episode metadata lookup began")
        let metadata = try JSONDecoder().decode(PlexMetadata.self, from: Data(
            #"{"ratingKey":"e1","type":"episode","title":"e1","duration":100000}"#.utf8))
        let vm = UniversalPlayerViewModel(metadata: metadata, serverURL: "http://127.0.0.1:9", authToken: "t")
        vm.plexMetadataLookup = { _, _, _ in
            entered.fulfill()
            await gate.wait()
            return metadata
        }
        let transition = Task { await vm.handlePlaybackEnded() }
        await fulfillment(of: [entered], timeout: 2)
        vm.pause() // Check the request, before an engine state callback is delivered.
        await gate.open()
        await transition.value
        XCTAssertEqual(vm.metadata.ratingKey, "e1")
        XCTAssertNil(vm.nextEpisode)
        XCTAssertEqual(vm.postVideoState, .hidden)
        XCTAssertFalse(vm.shouldDismiss)
    }

    func test_pauseDuringImmediatePlexQueuePreparationDoesNotAdvance() async throws {
        immediateDefaults(credits: .upNext)
        let gate = Gate()
        let entered = expectation(description: "next Plex metadata lookup began")
        let first = item("e1", kind: .episode, season: 1, number: 1)
        let second = item("e2", kind: .episode, season: 1, number: 2)
        let entries = [first, second].enumerated().map { PlaylistEntry(entryID: "pl\($0.offset)", item: $0.element) }
        let current = try JSONDecoder().decode(PlexMetadata.self, from: Data(
            #"{"ratingKey":"e1","type":"episode","title":"e1","duration":100000}"#.utf8))
        let next = try JSONDecoder().decode(PlexMetadata.self, from: Data(
            #"{"ratingKey":"e2","type":"episode","title":"e2","duration":100000,"Media":[{"id":1,"Part":[{"id":1,"key":"/part"}]}]}"#.utf8))
        let vm = UniversalPlayerViewModel(metadata: current, serverURL: "http://127.0.0.1:9", authToken: "t",
                                          playQueue: PlayQueue(entries: entries, startingAt: 0))
        vm.plexMetadataFetch = { _, _, _ in
            entered.fulfill()
            await gate.wait()
            return next
        }
        let transition = Task { await vm.handlePlaybackEnded() }
        await fulfillment(of: [entered], timeout: 2)
        vm.updatePlaybackState(.paused) // Also cover pauses originating in the engine.
        await gate.open()
        await transition.value
        XCTAssertEqual(vm.metadata.ratingKey, "e1")
        XCTAssertEqual(vm.playQueue?.index, 0)
        XCTAssertEqual(vm.postVideoState, .hidden)
        XCTAssertFalse(vm.shouldDismiss)
    }

    func test_pauseDuringImmediatePreparationRearmsCreditsOnResume() async throws {
        immediateDefaults(credits: .upNext)
        let gate = Gate()
        let entered = expectation(description: "next stream preparation began")
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        let reporter = RecordingReporter()
        provider.reporter = reporter
        provider.detailGate = { entered.fulfill(); await gate.wait() }
        let first = item("e1", kind: .episode, season: 1, number: 1)
        let second = item("e2", kind: .episode, season: 1, number: 2)
        let credits = PlaybackExtras(markers: [PlaybackMarker(kind: .credits, start: 90, end: 100)])
        let vm = queueVM(provider, [first, second], at: 0, next: second, extras: credits)
        var states: [PostVideoState] = []
        let sink = vm.$postVideoState.sink { states.append($0) }
        vm.checkMarkers(at: 90)
        await fulfillment(of: [entered], timeout: 2)
        vm.pause()
        provider.detailGate = nil // A resumed attempt must not fulfill the one-shot expectation again.
        await gate.open()
        try await Task.sleep(nanoseconds: 50_000_000)
        vm.checkMarkers(at: 90) // A paused time update must not retry it.
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(vm.metadata.ratingKey, "e1")
        XCTAssertEqual(vm.playQueue?.index, 0)
        XCTAssertFalse(reporter.events.contains { $0.hasPrefix("stopped") })
        XCTAssertTrue(provider.markedPlayed.isEmpty)
        vm.resume()
        vm.checkMarkers(at: 90)
        try await Task.sleep(nanoseconds: 100_000_000)
        sink.cancel()
        XCTAssertEqual(vm.metadata.ratingKey, "e2")
        XCTAssertEqual(provider.markedPlayed.map(\.itemID), ["e1"])
        XCTAssertTrue(states.allSatisfy { $0 == .hidden })
    }

    func test_immediateEOFAdvancesEvenWhenPaused() async {
        immediateDefaults()
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        let first = item("e1", kind: .episode, season: 1, number: 1)
        let second = item("e2", kind: .episode, season: 1, number: 2)
        let vm = queueVM(provider, [first, second], at: 0, next: second)
        vm.pause()
        await vm.finishPlayback()
        XCTAssertEqual(vm.metadata.ratingKey, "e2")
        XCTAssertEqual(provider.markedPlayed.map(\.itemID), ["e1"])
        XCTAssertFalse(vm.shouldDismiss)
        XCTAssertEqual(vm.postVideoState, .hidden)
    }

    func test_immediateEOFQueuedDuringPausedCreditsPreparationStillAdvances() async throws {
        immediateDefaults(credits: .upNext)
        let gate = Gate()
        let entered = expectation(description: "next stream preparation began")
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        provider.detailGate = { entered.fulfill(); await gate.wait() }
        let first = item("e1", kind: .episode, season: 1, number: 1)
        let second = item("e2", kind: .episode, season: 1, number: 2)
        let vm = queueVM(provider, [first, second], at: 0, next: second)
        let transition = Task { await vm.handlePlaybackEnded() }
        await fulfillment(of: [entered], timeout: 2)
        vm.pause()
        await vm.finishPlayback()
        provider.detailGate = nil // The queued EOF attempt starts a new lookup.
        await gate.open()
        await transition.value
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(vm.metadata.ratingKey, "e2")
        XCTAssertEqual(provider.markedPlayed.map(\.itemID), ["e1"])
        XCTAssertFalse(vm.shouldDismiss)
        XCTAssertEqual(vm.postVideoState, .hidden)
    }

    func test_shortRewindDuringPreparationRearmsCreditsTransition() async throws {
        immediateDefaults(credits: .upNext)
        let gate = Gate()
        let entered = expectation(description: "next stream lookup began")
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        let reporter = RecordingReporter()
        provider.reporter = reporter
        provider.detailGate = { entered.fulfill(); await gate.wait() }
        let first = item("e1", kind: .episode, season: 1, number: 1)
        let second = item("e2", kind: .episode, season: 1, number: 2)
        let credits = PlaybackExtras(markers: [PlaybackMarker(kind: .credits, start: 90, end: 100)])
        let vm = queueVM(provider, [first, second], at: 0, next: second, extras: credits)
        vm.checkMarkers(at: 90)
        await fulfillment(of: [entered], timeout: 2)
        await vm.seek(to: 89)
        await gate.open()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(vm.metadata.ratingKey, "e1")
        XCTAssertFalse(reporter.events.contains { $0.hasPrefix("stopped") })
        vm.reportPlaybackProgress(time: 89, force: true)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(reporter.events.contains("progress(89.0)"))
        provider.detailGate = nil
        vm.checkMarkers(at: 90)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(vm.metadata.ratingKey, "e2")
        XCTAssertEqual(provider.markedPlayed.map(\.itemID), ["e1"])
    }

    func test_immediateAdvanceKeepsExplicitInfoPanelOpen() async {
        immediateDefaults()
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        let first = item("e1", kind: .episode, season: 1, number: 1)
        let next = item("e2", kind: .episode, season: 1, number: 2)
        let vm = queueVM(provider, [first, next], at: 0, next: next)
        vm.showControls = true
        vm.isRailPanelOpen = true
        await vm.handlePlaybackEnded()
        XCTAssertEqual(vm.metadata.ratingKey, "e2")
        XCTAssertTrue(vm.showControls)
    }

    func test_lastItem_hasNoNext() async {
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        let vm = queueVM(provider, [item("m1"), item("m2")], at: 1)

        await vm.finishPlayback()
        XCTAssertEqual(vm.postVideoState, .hidden)
        XCTAssertNil(vm.nextEpisode)
        XCTAssertTrue(vm.shouldDismiss)
    }

    /// An item with no Up Next card never publishes `.loading`: the container mounts the card for it (#497).
    func test_noUpNextCard_neverPublishesLoading() async {
        for kind in [MediaKind.movie] {
            let current = item("e1", kind: kind, season: 1, number: 1)
            let url = URL(string: "http://media.local/e1")!
            let playback = ProviderPlayback(
                provider: StubMediaProvider(id: pid, kind: .jellyfin), item: current, detail: detail(current, url: url),
                stream: StreamInfo(source: source(url: url), playSessionID: "ps1", trackInfoAvailable: true),
                extras: PlaybackExtras())
            let vm = UniversalPlayerViewModel(providerPlayback: playback, startOffset: nil)
            vm.reportPlaybackState(.playing)

            var states: [PostVideoState] = []
            let sink = vm.$postVideoState.sink { states.append($0) }
            await vm.finishPlayback()
            sink.cancel()

            XCTAssertEqual(states, [.hidden], "\(kind)")
            XCTAssertTrue(vm.shouldDismiss, "\(kind)")
        }
    }

    /// Movies run the end funnel twice: the credits trigger, then `.ended`.
    func test_secondEndPass_doesNotDismissWhileCardShows() async {
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        let m2 = item("m2")
        let vm = queueVM(provider, [item("m1"), m2], at: 0, next: m2)

        await vm.handlePlaybackEnded()
        await vm.finishPlayback()
        XCTAssertEqual(vm.postVideoState, .showingEpisodeSummary)
        XCTAssertFalse(vm.shouldDismiss)
        vm.cancelCountdown()
    }

    func test_nextEntry_startsAtItsResumePoint() async {
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        let m2 = item("m2", offset: 30)
        let vm = queueVM(provider, [item("m1"), m2], at: 0, next: m2)

        await vm.handlePlaybackEnded()
        vm.cancelCountdown()
        await vm.playNextEpisode()
        XCTAssertEqual(vm.metadata.ratingKey, "m2")
        XCTAssertEqual(vm.playQueue?.index, 1)
        XCTAssertEqual(vm.startOffset, 30)
    }

    func test_hasNextItem_followsThePlaylist() {
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        XCTAssertTrue(queueVM(provider, [item("m1"), item("m2")], at: 0).hasNextItem)
        XCTAssertFalse(queueVM(provider, [item("m1"), item("m2")], at: 1).hasNextItem)
    }

    /// Siri's "next episode" mid-item moves the playlist on and leaves the item it left resumable.
    func test_skipToNextItem_midItem_playsTheNextEntry_andDoesNotMarkPlayed() async {
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        let m2 = item("m2")
        let vm = queueVM(provider, [item("m1"), m2, item("m3")], at: 0, next: m2)

        await vm.skipToNextItem()
        XCTAssertEqual(vm.metadata.ratingKey, "m2")
        XCTAssertEqual(vm.playQueue?.index, 1)
        XCTAssertTrue(provider.markedPlayed.isEmpty)
    }

    /// A pick that failed leaves `nextEpisode` on its entry; a skip still goes by position.
    func test_skipToNextItem_afterFailedPick_playsTheNextEntry() async {
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        let m2 = item("m2")
        let vm = queueVM(provider, [item("m1"), m2, item("m3")], at: 0)

        await vm.playQueueEntry(at: 2)  // No detail: the prepare fails and m1 plays on.
        XCTAssertEqual(vm.metadata.ratingKey, "m1")
        XCTAssertEqual(vm.nextEpisode?.ratingKey, "m3")

        provider.detailResult = detail(m2)
        await vm.skipToNextItem()
        XCTAssertEqual(vm.metadata.ratingKey, "m2")
        XCTAssertEqual(vm.playQueue?.index, 1)
    }

    func test_skipToNextItem_movieOutsideAPlaylist_doesNothing() async {
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        let m1 = item("m1")
        let url = URL(string: "http://media.local/m1")!
        let playback = ProviderPlayback(provider: provider, item: m1, detail: detail(m1, url: url),
                                        stream: StreamInfo(source: source(url: url), playSessionID: "ps1",
                                                           trackInfoAvailable: true),
                                        extras: PlaybackExtras())
        let vm = UniversalPlayerViewModel(providerPlayback: playback, startOffset: nil)
        vm.reportPlaybackState(.playing)

        await vm.skipToNextItem()
        XCTAssertEqual(vm.metadata.ratingKey, "m1")
        XCTAssertFalse(vm.hasNextItem)
        XCTAssertTrue(provider.playbackCalls.isEmpty)
    }

    /// A pick from the list goes by position, so the same title again still plays.
    func test_queueJump_sameTitleLaterInList() async {
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        let m1 = item("m1")
        let vm = queueVM(provider, [m1, item("m2"), m1], at: 0, next: m1)

        await vm.playQueueEntry(at: 2)
        XCTAssertEqual(vm.playQueue?.index, 2)
        let after = await vm.fetchNextEpisode()
        XCTAssertNil(after)
    }

    /// A pick mid-item keeps the item it left resumable: stopped at its position, never marked played.
    func test_queueJump_midItem_reportsPositionAndDoesNotMarkPlayed() async {
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        let recorder = RecordingReporter()
        provider.reporter = recorder
        let m4 = item("m4")
        let vm = queueVM(provider, [item("m1"), item("m2"), item("m3"), m4], at: 0, next: m4)

        await vm.playQueueEntry(at: 3)
        XCTAssertEqual(vm.playQueue?.index, 3)
        XCTAssertTrue(provider.markedPlayed.isEmpty)
        // The outgoing session ends at the playhead (0 here: no engine drives the clock).
        XCTAssertEqual(Array(recorder.events.prefix(2)), ["start", "stopped(0.0)"])
    }

    /// After the credits, a pick still marks the finished item played.
    func test_queueJump_afterCredits_marksPlayed() async {
        let provider = StubMediaProvider(id: pid, kind: .jellyfin)
        let m2 = item("m2")
        let vm = queueVM(provider, [item("m1"), m2, item("m3")], at: 0, next: m2)

        await vm.handlePlaybackEnded()
        vm.cancelCountdown()
        provider.detailResult = detail(item("m3"))
        await vm.playQueueEntry(at: 2)
        XCTAssertEqual(vm.playQueue?.index, 2)
        XCTAssertTrue(provider.markedPlayed.map(\.itemID).contains("m1"))
    }
}

/// Plex path: a preload for another entry must never decide what a jump plays.
@MainActor
final class PlaylistPlexJumpTests: XCTestCase {
    /// Opens once; every waiter before and after goes through.
    private actor Gate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func open() {
            isOpen = true
            waiters.forEach { $0.resume() }
            waiters = []
        }
    }

    private func entry(_ id: String) -> PlaylistEntry {
        PlaylistEntry(entryID: "pl-\(id)", item: MediaItem(
            ref: MediaItemRef(providerID: "plex:test", itemID: id), kind: .movie, title: id, sortTitle: nil,
            overview: nil, year: 2016, runtime: 100, parentRef: nil, grandparentRef: nil,
            episodeNumber: nil, seasonNumber: nil, childProgress: nil,
            userState: MediaUserState(isPlayed: false, viewOffset: 0, isFavorite: false, lastViewedAt: nil),
            artwork: MediaArtwork(poster: nil, backdrop: nil, thumbnail: nil, logo: nil),
            parentArtwork: nil, grandparentArtwork: nil))
    }

    private static func full(_ id: String) -> PlexMetadata {
        let json = #"{"ratingKey":"\#(id)","type":"movie","title":"\#(id)","duration":100000,"Media":[{"id":1,"#
            + #""Part":[{"id":1,"key":"/library/parts/1/\#(id).mkv"}]}]}"#
        return try! JSONDecoder().decode(PlexMetadata.self, from: Data(json.utf8))
    }

    func test_jumpDuringStalePreload_playsTheJumpTarget() async {
        let entries = ["m1", "m2", "m3"].map(entry)
        // Port 9 refuses at once, so watched-marking and the start fail fast.
        let vm = UniversalPlayerViewModel(metadata: Self.full("m1"), serverURL: "http://127.0.0.1:9", authToken: "t",
                                          playQueue: PlayQueue(entries: entries, startingAt: 0))
        let gate = Gate()
        vm.plexMetadataFetch = { _, _, key in
            // The card's preload for m2 is held until the jump asks for m3, then lands late.
            if key == "m2" { await gate.wait() } else { await gate.open() }
            return Self.full(key)
        }

        await vm.handlePlaybackEnded()
        XCTAssertEqual(vm.nextEpisode?.ratingKey, "m2")
        vm.cancelCountdown()
        await vm.playQueueEntry(at: 2)

        XCTAssertEqual(vm.metadata.ratingKey, "m3")
        XCTAssertEqual(vm.playQueue?.index, 2)
    }

    /// The credits trigger fires while the jump fetches: Up Next re-points at m2
    /// and its preload writes while the jump marks m1 watched.
    func test_creditsTriggerDuringJump_playsTheJumpTarget() async {
        let entries = ["m1", "m2", "m3"].map(entry)
        let vm = UniversalPlayerViewModel(metadata: Self.full("m1"), serverURL: "http://127.0.0.1:9", authToken: "t",
                                          playQueue: PlayQueue(entries: entries, startingAt: 0))
        var triggered = false
        vm.plexMetadataFetch = { [weak vm] _, _, key in
            if key == "m3", !triggered {
                triggered = true
                await vm?.handlePlaybackEnded()
                vm?.cancelCountdown()
            }
            return Self.full(key)
        }

        await vm.playQueueEntry(at: 2)

        XCTAssertTrue(triggered)
        XCTAssertEqual(vm.metadata.ratingKey, "m3")
        XCTAssertEqual(vm.playQueue?.index, 2)
    }
}
