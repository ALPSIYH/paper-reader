import SwiftUI

struct DeskGroup: Identifiable, Equatable, Decodable {
    let id: String
    let name: String
    let kind: String
    let paperIDs: Set<String>
}

@MainActor
final class DeskCategories: ObservableObject {
    enum State: Equatable {
        case idle, loading(Int), ready(Int, [DeskGroup]), failed(Int)
    }
    private struct Membership: Decodable { let groups: [DeskGroup] }
    @Published private(set) var state: State = .idle
    private var request = 0

    func load(_ revision: Int?, fetch: () async throws -> [DeskGroup] = {
        try await API.get(Membership.self, "collections/desk-members").groups
    }) async {
        guard !Task.isCancelled else { return }
        request += 1
        let current = request
        guard let revision else {
            if case .loading = state { state = .idle }
            return
        }
        if case let .ready(cached, _) = state, cached == revision { return }
        state = .loading(revision)
        do {
            let groups = try await fetch()
            guard current == request, !Task.isCancelled else { return }
            state = .ready(revision, groups)
        } catch {
            guard current == request, !Task.isCancelled else { return }
            state = .failed(revision)
        }
    }
}
