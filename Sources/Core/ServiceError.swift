public enum ServiceError: Error {
    case unknown(String)
    case decodeFailed
    case remoteMethodNotDefined
    case databaseUnavailable
    case accountChanged
    case syncInProgress
    case invalidChange
    case recordMissing
    case invalidIdentity
    case conflict(Int)
    case invalidPagination
    case httpStatus(Int)
    case ambiguousUpload
}
