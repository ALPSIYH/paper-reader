import Foundation
import ReaderCore

/// Use the same library-level fields as PaperLib without requesting a cloud database download.
enum MobileCatalogAlignment {
    static func apply(_ scanned: [LibraryPaper], previous: [LibraryPaper], selection: URL) -> [LibraryPaper] {
        guard selection.lastPathComponent != "papers" else { return canonicalAuthors(scanned) }
        let rows = LibraryFilterIndex.read(root: selection)
        let prior = Dictionary(previous.filter { !$0.isLocal }.map { ($0.id, $0) }, uniquingKeysWith: { a,_ in a })
        return scanned.map { paper in
            guard !paper.isLocal, paper.metadataAvailable else { return paper }
            var item = paper
            let row = rows[paper.id]
            let cached = prior[paper.id].flatMap { $0.directory.standardizedFileURL == paper.directory.standardizedFileURL ? $0 : nil }
            if let tags = item.libraryTags, tags.isEmpty {
                if let row { item.tags = row.tags }
                else if let cached, cached.libraryTags?.isEmpty == true { item.tags = cached.tags }
            }
            if let row, row.projectsAvailable {
                item.collections = row.projects
                item.projectRoles = row.rolesAvailable ? row.roles : nil
            } else if let cached, let roles = cached.projectRoles {
                // Keep known roles only while their project is still present.
                if item.collections.isEmpty { item.collections = cached.collections }
                item.projectRoles = roles.filter { item.collections.contains($0.key) }
            }
            if item.title == item.id, let title = row?.title, !title.isEmpty { item.title = title }
            if item.authors.isEmpty { item.authors = row?.authors ?? "" }
            else { item.authors = LibraryFilterIndex.authorLine(item.authors) }
            if item.year.isEmpty || item.year == "0" { item.year = row?.year ?? item.year }
            if item.journal.isEmpty { item.journal = row?.journal ?? "" }
            if item.doi?.isEmpty != false { item.doi = row?.doi ?? cached?.doi }
            if item.titleZH.isEmpty { item.titleZH = cached?.titleZH ?? "" }
            return item
        }
    }

    static func canonicalAuthors(_ papers: [LibraryPaper]) -> [LibraryPaper] {
        var items = papers
        for index in items.indices where !items[index].isLocal {
            let authors = items[index].authors
            if authors.contains("|") || authors.contains(";") || authors.contains("；") {
                items[index].authors = LibraryFilterIndex.authorLine(authors)
            }
        }
        return items
    }
}
