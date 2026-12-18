import Foundation
import Darwin

/// Supplemental fields for the caller's existing catalog scan. Never enumerates
/// papers, requests iCloud downloads, or builds a PaperLib cache on disk.
public enum LibraryFilterIndex {
    public static func authorLine(_ text: String) -> String {
        PaperLib.authors(.str(text))
    }

    public struct Entry: Sendable, Equatable, Codable {
        public let tags: [String]
        public let title, authors, journal, year, doi: String
        public fileprivate(set) var projects: [String] = []
        public fileprivate(set) var roles: [String: String] = [:]
        /// A missing table or column must not erase existing project metadata.
        public fileprivate(set) var projectsAvailable = false
        public fileprivate(set) var rolesAvailable = false
    }

    /// Run on the background scanner while the grant for the library root is held.
    /// An absent, incomplete or unavailable database leaves the file catalog intact.
    public static func read(root: URL) -> [String: Entry] {
        guard root.isFileURL, !Task.isCancelled else { return [:] }
        let library = PaperLib(root: root.path, cacheDir: nil)
        guard localFile(library.dbPath),
              ["-journal", "-wal", "-shm"].allSatisfy({ localFile(library.dbPath + $0, optional: true) }),
              let db = library.db() else { return [:] }
        do {
            let columns = Set(try db.all("PRAGMA table_info(papers)").compactMap { $0["name"]?.string })
            guard columns.contains("paper_id") else { return [:] }
            let names = ["paper_id", "tags", "title", "authors", "journal", "year", "doi"].filter(columns.contains)
            var entries: [String: Entry] = [:]
            for row in try db.all("SELECT \(names.joined(separator: ", ")) FROM papers") {
                guard !Task.isCancelled else { return [:] }
                guard let id = row["paper_id"]?.string, !id.isEmpty else { continue }
                let year = PaperLib.year(row["year"] ?? .null)
                entries[id] = Entry(tags: PaperLib.strList(row["tags"] ?? .null),
                                    title: PaperLib.str(row["title"] ?? .null),
                                    authors: PaperLib.authors(row["authors"] ?? .null),
                                    journal: PaperLib.str(row["journal"] ?? .null),
                                    year: year == 0 ? "" : String(year),
                                    doi: PaperLib.str(row["doi"] ?? .null))
            }
            let projects = Set(try db.all("PRAGMA table_info(paper_projects)").compactMap { $0["name"]?.string })
            guard projects.isSuperset(of: ["paper_id", "project_name"]) else { return entries }
            let withRoles = projects.contains("role")
            let fields = withRoles ? "paper_id, project_name, role" : "paper_id, project_name"
            let memberships = try db.all("SELECT \(fields) FROM paper_projects")
            for row in memberships {
                guard !Task.isCancelled else { return [:] }
                guard let id = row["paper_id"]?.string, entries[id] != nil,
                      let name = row["project_name"]?.string, !name.isEmpty else { continue }
                if entries[id]?.projects.contains(name) != true { entries[id]?.projects.append(name) }
                let role = PaperLib.str(row["role"] ?? .null)
                if !role.isEmpty { entries[id]?.roles[name] = role }
            }
            for id in entries.keys {
                entries[id]?.projects.sort(by: PLPy.less)
                entries[id]?.projectsAvailable = true
                entries[id]?.rolesAvailable = withRoles
            }
            return entries
        } catch {
            return [:]
        }
    }

    // Check both SQLite and its sidecars before SQLite is allowed to open them.
    // lstat also rejects a library.db link that would escape the selected directory.
    private static func localFile(_ path: String, optional: Bool = false) -> Bool {
        var status = Darwin.stat()
        guard lstat(path, &status) == 0 else { return optional && errno == ENOENT }
        guard status.st_mode & S_IFMT == S_IFREG, status.st_flags & PLFile.dataless == 0,
              optional || status.st_size > 0, FileManager.default.isReadableFile(atPath: path),
              let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [
                .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey
              ]) else { return false }
        if values.isUbiquitousItem == true {
            return values.ubiquitousItemDownloadingStatus == .current || values.ubiquitousItemDownloadingStatus == .downloaded
        }
        return values.ubiquitousItemDownloadingStatus != .notDownloaded
    }
}
