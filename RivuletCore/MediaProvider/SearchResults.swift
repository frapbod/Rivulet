// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Copyright (C) 2025-2026 Bain Gurley

//
//  SearchResults.swift
//  Rivulet
//
//  Search over every server at once and the sections its results fall into.
//

import Foundation

nonisolated enum SearchResults {
    /// `shows` is everything that is not a movie (the Mac's TV Shows); `series` and `episodes`
    /// split that in two for the search tabs (`SearchTab`).
    enum Scope: CaseIterable, Sendable {
        case all, movies, shows, series, episodes

        func includes(_ kind: MediaKind) -> Bool {
            switch self {
            case .all: true
            case .movies: kind == .movie
            case .shows: kind != .movie
            case .series: kind == .show
            case .episodes: kind == .episode || kind == .season
            }
        }
    }

    enum Section: Hashable, Sendable {
        case movies, shows
        case collection(String), genre(String)
        case people, episodes
    }

    struct Group: Equatable, Sendable, Identifiable {
        /// The server, set only while several are searched.
        let providerID: String?
        let section: Section
        let items: [MediaItem]
        var people: [MediaPerson] = []
        var id: String { "\(providerID ?? "")|\(section)" }
    }

    static let kinds: Set<MediaKind> = [.movie, .show, .season, .episode]

    typealias Answer = PlexHubSearch.Answer
    typealias Publish = @MainActor @Sendable (Answer) -> Void

    struct Source: Sendable {
        let name: String
        let load: @Sendable (@escaping Publish) async throws -> Answer

        init(name: String, load: @escaping @Sendable (@escaping Publish) async throws -> Answer) {
            self.name = name
            self.load = load
        }

        @MainActor init(_ provider: any MediaProvider, query: String, libraries: [String]? = nil) {
            self.init(name: provider.displayName) { publish in
                if let plex = provider as? PlexProvider {
                    return try await plex.searchAnswer(query, inLibraries: libraries, publish: publish)
                }
                let hits = try await provider.searchHits(query, inLibraries: libraries)
                return Answer(hits: hits, music: [])
            }
        }
    }

    /// Slots stay in provider order even when the last server answers first.
    struct Snapshot: Sendable {
        let names: [String]
        var answers: [Int: Answer] = [:]
        var finished: Set<Int> = []
        var failures: [Int: Error] = [:]

        var error: Error? { failures.count == names.count ? failures[0] : nil }
        var status: String {
            names.indices.compactMap { i -> String? in
                if failures[i] != nil { return String(localized: "\(names[i]) unavailable") }
                if !finished.contains(i) { return String(localized: "Searching \(names[i])…") }
                return nil
            }.joined(separator: " · ")
        }

        func hits(from start: Int = 0) -> SearchHits {
            var merged = SearchHits()
            var seen = Set<MediaItemRef>()
            for i in names.indices.dropFirst(start) {
                guard let hits = answers[i]?.hits else { continue }
                merged.titles += hits.titles.filter { kinds.contains($0.kind) && seen.insert($0.ref).inserted }
                merged.people += hits.people
                merged.shelves += hits.shelves
            }
            return merged
        }
    }

    /// Structured children inherit cancellation from the page's query task. Check again
    /// on the UI actor because a transport may still return after cancellation.
    @MainActor static func run(_ sources: [Source], update: @escaping @MainActor (Snapshot) -> Void) async -> Snapshot {
        var page = Snapshot(names: sources.map(\.name))
        guard !Task.isCancelled else { return page }
        update(page)
        await withTaskGroup(of: Void.self) { group in
            for (index, source) in sources.enumerated() {
                group.addTask { @MainActor in
                    guard !Task.isCancelled else { return }
                    do {
                        let answer = try await source.load { partial in
                            guard !Task.isCancelled else { return }
                            page.answers[index] = partial
                            update(page)
                        }
                        guard !Task.isCancelled else { return }
                        page.answers[index] = answer
                    } catch {
                        guard !Task.isCancelled else { return }
                        page.failures[index] = error
                    }
                    page.finished.insert(index)
                    update(page)
                }
            }
        }
        return page
    }

    @MainActor @discardableResult
    static func search(_ query: String, providers: [any MediaProvider],
                       update: @escaping @MainActor @Sendable (Snapshot) -> Void = { _ in }) async throws -> SearchHits {
        let page = await run(providers.map { Source($0, query: query) }, update: update)
        try Task.checkCancellation()
        if let error = page.error { throw error }
        return page.hits()
    }

    /// Per server: Movies, TV Shows, each collection and genre shelf, People, Episodes. With
    /// several servers each server's own, in `providerOrder`. People show only under All. Shelves
    /// leave out the titles `shown` above them, by default every movie and show found by name.
    static func groups(_ hits: SearchHits, scope: Scope, providerOrder: [String],
                       shown: Set<MediaItemRef>? = nil) -> [Group] {
        let visible = hits.titles.filter { scope.includes($0.kind) }
        let people = scope == .all ? hits.people : []
        let shelves = hits.shelves.compactMap { shelf -> SearchShelf? in
            var shelf = shelf
            shelf.items = shelf.items.filter { scope.includes($0.kind) }
            return shelf.items.isEmpty ? nil : shelf
        }
        func owner(of shelf: SearchShelf) -> String? { shelf.items.first?.ref.providerID }
        let present = Set(visible.map(\.ref.providerID) + people.compactMap(\.providerID) + shelves.compactMap(owner))
        let multi = present.count > 1
        func section(_ kind: MediaKind) -> Section? {
            switch kind {
            case .movie: .movies
            case .season where scope == .episodes: .episodes
            case .show, .season: .shows
            case .episode: .episodes
            default: nil
            }
        }
        let servers: [String?] = multi
            ? providerOrder.filter(present.contains) + present.subtracting(providerOrder).sorted()
            : [nil]
        return servers.flatMap { server -> [Group] in
            func mine(_ id: String?) -> Bool { server == nil || id == server }
            func titles(_ wanted: Section) -> Group? {
                let items = visible.filter { section($0.kind) == wanted && mine($0.ref.providerID) }
                return items.isEmpty ? nil : Group(providerID: server, section: wanted, items: items)
            }
            let named = [titles(.movies), titles(.shows)].compactMap { $0 }
            let shelfGroups = distinct(shelves.filter { mine(owner(of: $0)) },
                                       excluding: shown ?? Set(named.flatMap(\.items).map(\.ref)))
                .map { Group(providerID: server, section: $0.kind == .collection ? .collection($0.name) : .genre($0.name),
                             items: $0.items) }
            let serverPeople = people.filter { mine($0.providerID) }
            let peopleGroup = serverPeople.isEmpty ? [] : [Group(providerID: server, section: .people, items: [], people: serverPeople)]
            return named + shelfGroups + peopleGroup + [titles(.episodes)].compactMap { $0 }
        }
    }

    /// Each shelf without the titles already shown above it; an emptied shelf is dropped.
    static func distinct(_ shelves: [SearchShelf], excluding shown: Set<MediaItemRef>) -> [SearchShelf] {
        var seen = shown
        return shelves.compactMap { shelf in
            var shelf = shelf
            shelf.items = shelf.items.filter { seen.insert($0.ref).inserted }
            return shelf.items.isEmpty ? nil : shelf
        }
    }
}
