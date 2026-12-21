import FMDB
import SwiftyJSON

class SQLHelper: @unchecked Sendable {
    static let shared = SQLHelper() // Singleton instance
    
    struct DatabaseConstants {
        static let databaseName = "fyno.db"
        static let reqTableName = "requests"
        static let cbTableName = "callbacks"
        static let columnId = "id"
        static let columnUrl = "url"
        static let columnPostData = "post_data"
        static let columnMethod = "method"
        static let columnLastProcessedAt = "last_processed_at"
        static let columnStatus = "status"
    }
        
    private var databaseQueue: FMDatabaseQueue? = nil
        
    private init() {
        // Private initializer to enforce singleton pattern
        setupDatabase()
    }
    
    private func setupDatabase() {
        guard let documentsDirectory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            // Never crash the host app: without a database requests fail with an error instead.
            FynoLog.error("Unable to locate the documents directory; request queue disabled", .database)
            return
        }
        
        // The directory is not guaranteed to exist (e.g. in some extension or test containers),
        // and SQLite cannot create a database file in a missing directory.
        try? FileManager.default.createDirectory(at: documentsDirectory, withIntermediateDirectories: true)
        
        let databasePath = documentsDirectory.appendingPathComponent("\(DatabaseConstants.databaseName).sqlite")
        
        guard let queue = FMDatabaseQueue(path: databasePath.path) else {
            FynoLog.error("Unable to open the request database; request queue disabled", .database)
            return
        }
        databaseQueue = queue
        
        createTables()
    }
        
    private func createTables() {
        // Add your table creation SQL statements here
        let createReqTableQuery = """
            CREATE TABLE IF NOT EXISTS \(DatabaseConstants.reqTableName) (
                \(DatabaseConstants.columnId) INTEGER PRIMARY KEY AUTOINCREMENT,
                \(DatabaseConstants.columnUrl) TEXT,
                \(DatabaseConstants.columnPostData) TEXT,
                \(DatabaseConstants.columnMethod) TEXT,
                \(DatabaseConstants.columnLastProcessedAt) TIMESTAMP,
                \(DatabaseConstants.columnStatus) TEXT DEFAULT 'not_processed'
            )
        """
        
        let createCBTableQuery = """
            CREATE TABLE IF NOT EXISTS \(DatabaseConstants.cbTableName) (
                \(DatabaseConstants.columnId) INTEGER PRIMARY KEY AUTOINCREMENT,
                \(DatabaseConstants.columnUrl) TEXT,
                \(DatabaseConstants.columnPostData) TEXT,
                \(DatabaseConstants.columnMethod) TEXT,
                \(DatabaseConstants.columnLastProcessedAt) TIMESTAMP,
                \(DatabaseConstants.columnStatus) TEXT DEFAULT 'not_processed'
            )
        """

        databaseQueue?.inDatabase {database in
            do {
                try database.executeUpdate(createReqTableQuery, values: nil)
                try database.executeUpdate(createCBTableQuery, values: nil)
            } catch {
                FynoLog.error("Error creating table: \(error.localizedDescription)", .database)
            }
        }
    }
    
    func updateStatusAndLastProcessedTime(id: Int?, tableName: String, status: String) {
        guard let id = id, id != 0 else {
            return
        }
        
        let updateQuery = """
            UPDATE \(tableName) SET
            \(DatabaseConstants.columnStatus) = ?,
            \(DatabaseConstants.columnLastProcessedAt) = ?
            WHERE \(DatabaseConstants.columnId) = ?
        """
        
        databaseQueue?.inDatabase {database in
            do {
                try database.executeUpdate(updateQuery, values: [status, self.getCurrentTimestamp(), id])
            } catch {
                FynoLog.error("Error updating status and last processed time: \(error.localizedDescription)", .database)
                
            }
        }
    }
        
    func updateAllRequestsToNotProcessed() {
        let updateRequestQuery = """
            UPDATE \(DatabaseConstants.reqTableName) SET
            \(DatabaseConstants.columnStatus) = ?,
            \(DatabaseConstants.columnLastProcessedAt) = ?
        """
        
        let updateCBQuery = """
            UPDATE \(DatabaseConstants.cbTableName) SET
            \(DatabaseConstants.columnStatus) = ?,
            \(DatabaseConstants.columnLastProcessedAt) = ?
        """
        
        databaseQueue?.inDatabase {database in
            do {
                try database.executeUpdate(updateRequestQuery, values: ["not_processed", self.getCurrentTimestamp()])
                try database.executeUpdate(updateCBQuery, values: ["not_processed", self.getCurrentTimestamp()])
            } catch {
                FynoLog.error("Error updating all requests to not processed: \(error.localizedDescription)", .database)
            }
        }
    }
    
    private func getCurrentTimestamp() -> Int64 {
        return Int64(Date().timeIntervalSince1970 * 1000)
    }
    
    /// Saves a request and returns its row id, or nil if it could not be saved.
    @discardableResult
    func insertRequest(request: RequestHandler.Request, tableName: String) -> Int? {
        let insertQuery = """
                    INSERT INTO \(tableName) (
                    \(DatabaseConstants.columnUrl),
                    \(DatabaseConstants.columnPostData),
                    \(DatabaseConstants.columnMethod),
                    \(DatabaseConstants.columnLastProcessedAt),
                    \(DatabaseConstants.columnStatus)
                    ) VALUES (?, ?, ?, ?, 'not_processed')
                    """
        let values: [Any] = [
            request.url,
            request.payload?.rawString(options: []) ?? "",
            request.method,
            getCurrentTimestamp()
        ]
        
        var rowID: Int?
        databaseQueue?.inDatabase {database in
            do {
                try database.executeUpdate(insertQuery, values: values)
                rowID = Int(database.lastInsertRowId)
                FynoLog.debug("Insert request to SQLite successful", .database)
            } catch {
                FynoLog.error("Error inserting data: \(error.localizedDescription)", .database)
            }
        }
        return rowID
    }

    func deleteRequestByID(id: Int?, tableName: String) {
        guard let id = id, id != 0 else {
            return
        }
        
        let query = "DELETE FROM \(tableName) WHERE id = ?"
        
        databaseQueue?.inDatabase {database in
            do {
                try database.executeUpdate(query, values: [id])
                FynoLog.debug("Delete request from SQLite successful", .database)
            } catch {
                FynoLog.error("Error deleting data: \(error.localizedDescription)", .database)
            }
        }
    }
    
    /// Oldest queued request in the table. Requests are processed one at a time per table,
    /// so status is not used for selection (a row left "processing" by a killed process is retried).
    func getNextRequest(tableName: String) -> [String: Any]? {
        var resultDict: [String: Any]? = nil
        
        let query = "SELECT * FROM \(tableName) ORDER BY \(DatabaseConstants.columnId) ASC LIMIT 1"
        
        databaseQueue?.inDatabase { database in
            if let resultSet = database.executeQuery(query, withArgumentsIn: []) {
                if resultSet.next() {
                    resultDict = resultSet.resultDictionary as? [String: Any]
                }
                resultSet.close()
            } else {
                FynoLog.error("Failed to execute query: \(database.lastErrorMessage())", .database)
            }
        }
        
        return resultDict
    }
}


