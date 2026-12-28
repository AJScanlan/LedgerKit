import Foundation
import SQLite3

/// A direct SQLite connection for tests that must see or damage a store file
/// without going through LedgerKit, whose reader and writer are what is on trial.
///
/// It reads each value with the storage class SQLite reports, never converted.
/// Not `Sendable`: open, use and drop it inside one test.
final class RawDatabase {

    enum Value: Equatable {
        case null
        case integer(Int64)
        case real(Double)
        case text(Data)
        case blob(Data)
    }

    struct Failure: Error, CustomStringConvertible {
        let code: Int32
        let description: String
    }

    /// `SQLITE_CONSTRAINT_CHECK`. A compound macro, so Swift does not import it.
    static let checkFailed = SQLITE_CONSTRAINT | (1 << 8)

    private var handle: OpaquePointer?

    init(_ url: URL) throws {
        let code = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil)
        guard code == SQLITE_OK else { throw failure(code) }
        sqlite3_extended_result_codes(handle, 1)
    }

    deinit { sqlite3_close_v2(handle) }

    func execute(_ sql: String) throws {
        let code = sqlite3_exec(handle, sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw failure(code) }
    }

    func rows(_ sql: String) throws -> [[Value]] {
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard prepared == SQLITE_OK else { throw failure(prepared) }
        defer { sqlite3_finalize(statement) }

        var rows: [[Value]] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { return rows }
            guard code == SQLITE_ROW else { throw failure(code) }
            rows.append((0..<sqlite3_column_count(statement)).map { value(of: statement, at: $0) })
        }
    }

    func columns(of table: String) throws -> [String] {
        try strings("SELECT name FROM pragma_table_info('\(table)')")
    }

    func indexes(on table: String) throws -> [String] {
        try strings("SELECT name FROM sqlite_schema WHERE type = 'index' AND tbl_name = '\(table)'")
    }

    private func strings(_ sql: String) throws -> [String] {
        try rows(sql).compactMap { row in
            guard case .text(let bytes)? = row.first else { return nil }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    private func value(of statement: OpaquePointer?, at column: Int32) -> Value {
        // The type is read first: asking for the bytes may convert the value,
        // and SQLite leaves the type undefined after that.
        let type = sqlite3_column_type(statement, column)
        switch type {
        case SQLITE_INTEGER: return .integer(sqlite3_column_int64(statement, column))
        case SQLITE_FLOAT: return .real(sqlite3_column_double(statement, column))
        case SQLITE_NULL: return .null
        default:
            let start = sqlite3_column_blob(statement, column)
            let count = Int(sqlite3_column_bytes(statement, column))
            let bytes = start.map { Data(bytes: $0, count: count) } ?? Data()
            return type == SQLITE_TEXT ? .text(bytes) : .blob(bytes)
        }
    }

    private func failure(_ code: Int32) -> Failure {
        Failure(code: code, description: "SQLite \(code): \(String(cString: sqlite3_errmsg(handle)))")
    }
}
