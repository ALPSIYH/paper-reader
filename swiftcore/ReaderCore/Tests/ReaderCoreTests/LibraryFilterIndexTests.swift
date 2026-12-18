import Foundation
import SQLite3
import XCTest
@testable import ReaderCore

final class LibraryFilterIndexTests: XCTestCase {
    private var root: URL!
    private var file: URL { root.appendingPathComponent("library.db") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ReaderFilter \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func fixture(_ sql: String) throws {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open(file.path, &handle) == SQLITE_OK else { return XCTFail("Unable to open the temporary fixture") }
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(handle)))
    }

    func testCatalogFallbackAndRolesWithoutWrites() throws {
        try fixture("""
            CREATE TABLE papers(paper_id TEXT, title TEXT, authors TEXT, year INTEGER, tags TEXT, doi TEXT, journal TEXT);
            INSERT INTO papers VALUES ('A', ' Sample ', 'One | Two', 2012, '[" x ","y",42,""]', ' 10.1/demo ', ' J ');
            INSERT INTO papers VALUES ('B', NULL, NULL, NULL, 'alone', NULL, NULL);
            CREATE TABLE paper_projects(paper_id TEXT, project_name TEXT, role TEXT);
            INSERT INTO paper_projects VALUES ('A','Beta',' primary '),('A','Alpha',NULL),('A','Beta',''),('other','Alpha','secondary');
            """)
        let data = try Data(contentsOf: file)
        let index = LibraryFilterIndex.read(root: root)
        XCTAssertEqual(index.count, 2)
        let first = try XCTUnwrap(index["A"])
        XCTAssertEqual(first.tags, ["x","y","42"])
        XCTAssertEqual(first.projects, ["Alpha","Beta"])
        XCTAssertEqual(first.roles, ["Beta":"primary"])
        XCTAssertTrue(first.projectsAvailable && first.rolesAvailable)
        XCTAssertEqual([first.title, first.authors, first.year, first.doi, first.journal], ["Sample","One, Two","2012","10.1/demo","J"])
        let second = try XCTUnwrap(index["B"])
        XCTAssertEqual(second.tags, ["alone"])
        XCTAssertTrue(second.projectsAvailable && second.rolesAvailable && second.roles.isEmpty && second.doi.isEmpty && second.year.isEmpty)
        let payload = try JSONEncoder().encode(index)
        XCTAssertEqual(try JSONDecoder().decode([String:LibraryFilterIndex.Entry].self, from: payload), index)
        XCTAssertEqual(try Data(contentsOf: file), data)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["library.db"])
    }

    func testZeroPDFCountUsesVisibleFilesLikeTheReader() throws {
        try fixture("""
            CREATE TABLE papers(paper_id TEXT, pdf_count INTEGER);
            INSERT INTO papers VALUES ('A',0),('B',0),('C',0);
            """)
        for id in ["A","B","C"] {
            let path = root.appendingPathComponent("papers/\(id)/pdfs")
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            if id == "C" {
                try FileManager.default.createDirectory(at: path.appendingPathComponent("folder.pdf"), withIntermediateDirectories: false)
            } else {
                try Data("%PDF".utf8).write(to: path.appendingPathComponent(id == "A" ? "latest.PDF" : ".unready.pdf"))
            }
        }
        let library = PaperLib(root:root.path, cacheDir:nil)
        let index = library.index()
        XCTAssertEqual(index.byId["A"]?.hasPdf, true)
        XCTAssertEqual(index.byId["B"]?.hasPdf, false)
        XCTAssertEqual(index.byId["C"]?.hasPdf, false)
        for id in ["A","B","C"] {
            XCTAssertEqual(index.byId[id]?.hasPdf, try library.pdfPath(id) != nil)
        }
        XCTAssertEqual(LibraryFilterIndex.authorLine("A|B; C；D"), "A, B, C, D")
    }

    func testOldSchemaAndNoRoleColumn() throws {
        try fixture("""
            CREATE TABLE papers(paper_id TEXT, tags TEXT);
            INSERT INTO papers VALUES ('A', '["x"]');
            CREATE TABLE paper_projects(paper_id TEXT, project_name TEXT);
            INSERT INTO paper_projects VALUES ('A','One');
            """)
        let record = try XCTUnwrap(LibraryFilterIndex.read(root: root)["A"])
        XCTAssertEqual(record.projects, ["One"])
        XCTAssertTrue(record.projectsAvailable)
        XCTAssertFalse(record.rolesAvailable)
        XCTAssertTrue(record.roles.isEmpty && record.authors.isEmpty)
    }

    func testMissingDatabaseAndInvalidDataReturnEmpty() throws {
        XCTAssertTrue(LibraryFilterIndex.read(root: root).isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        let corrupt = Data("Not a database".utf8)
        try corrupt.write(to: file)
        XCTAssertTrue(LibraryFilterIndex.read(root: root).isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), corrupt)
    }

    func testRejectLinkedDatabaseAndSidecars() throws {
        try fixture("CREATE TABLE papers(paper_id TEXT); INSERT INTO papers VALUES ('A');")
        let noProjects = try XCTUnwrap(LibraryFilterIndex.read(root: root)["A"])
        XCTAssertFalse(noProjects.projectsAvailable || noProjects.rolesAvailable)
        let sidecar = root.appendingPathComponent("library.db-wal")
        try FileManager.default.createSymbolicLink(at: sidecar, withDestinationURL: file)
        XCTAssertTrue(LibraryFilterIndex.read(root: root).isEmpty)
        try FileManager.default.removeItem(at: sidecar)
        let target = root.appendingPathComponent("other.db")
        try FileManager.default.moveItem(at: file, to: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        XCTAssertTrue(LibraryFilterIndex.read(root: root).isEmpty)
    }
}
