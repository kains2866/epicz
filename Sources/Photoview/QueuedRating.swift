import Foundation

/// Windows register on the main thread in submission order. Only requests with
/// overlapping paths wait for one another on their respective viewer queues.
enum QueuedRating {
    typealias Identity = RawFileSafety.FileIdentity
    @MainActor private static var active: [URL: History] = [:]

    final class History {
        fileprivate var tail: DispatchGroup? // main thread only
        private var publications: [(Identity, Identity)] = [] // ordered by the predecessor groups

        func resolve(_ captured: Identity) -> Identity {
            publications.reduce(captured) { version, change in
                change.0.matchesSnapshot(version) ? change.1 : version
            }
        }

        func record(_ before: Identity, _ after: Identity) {
            if !before.matchesSnapshot(after) { publications.append((before, after)) }
        }
    }

    struct Request {
        private let predecessors: [DispatchGroup]
        private let completion = DispatchGroup()
        let histories: [URL: History]

        @MainActor init(_ urls: [URL]) {
            var previous: [DispatchGroup] = []
            var histories: [URL: History] = [:]
            completion.enter()
            for url in urls {
                let history = active[url] ?? History()
                if let tail = history.tail { previous.append(tail) }
                history.tail = completion
                active[url] = history
                histories[url] = history
            }
            self.histories = histories
            predecessors = previous
        }

        func perform<T>(_ work: () -> T) -> T {
            for predecessor in predecessors { predecessor.wait() }
            defer { completion.leave() }
            return work()
        }

        @MainActor func release() {
            for (url, history) in histories where history.tail === completion { active[url] = nil }
        }
    }

    struct Group {
        let targets: [URL] // selected URL followed by its known partner, if any
        let captured: [URL: Identity]

        init(_ targets: [URL]) {
            self.targets = targets
            captured = Identity.snapshot(targets)
        }

        func write(_ stars: Int, inventory: RawFileSafety.Directory?, histories: [URL: History]) -> Bool {
            guard let inventory, let first = targets.first, captured.count == targets.count else { return false }
            let siblings = inventory.members(of: first)
            guard siblings.contains(where: { $0.lastPathComponent == first.lastPathComponent }) else { return false }
            let pair = RawFileSafety.uniquePair(in: siblings)
            let expectedNames = Set(targets.map(\.lastPathComponent))
            if let pair, [pair.jpeg, pair.raw].contains(where: { $0.lastPathComponent == first.lastPathComponent }) {
                guard expectedNames == Set([pair.jpeg.lastPathComponent, pair.raw.lastPathComponent]) else { return false }
            } else if targets.count != 1 { return false }

            var versions = captured
            for (url, identity) in captured { versions[url] = histories[url]?.resolve(identity) }
            guard versions.count == targets.count else { return false }
            for url in targets {
                guard let before = versions[url], let after = Rating.writeVerified(stars, to: url, expected: before,
                    inventory: inventory, companionsMatch: {
                        versions.allSatisfy { $0.key == url || $0.value.stillMatches($0.key) }
                    }) else { return false }
                versions[url] = after
                histories[url]?.record(before, after)
            }
            return true
        }
    }
}
