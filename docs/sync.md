# Sync and storage contracts

## Local mutations

- Repository/service reads and mutations throw. No missing connection, failed query or write is converted into an empty collection/success.
- Record, baseline and pending-operation changes are one SQLite transaction. Internal primitives do not nest transactions; transactions never span network awaits.
- `create` allocates persisted, non-reusable negative IDs below the app's `-1` sentinel. Server IDs must be nonnegative. Inserts abort on collisions, never replace unrelated records.
- `TableProtocol.foreignKeys` declares child-field → parent-table relationships. Metadata registers per database; server acknowledgements remap existing children and persist mappings for stale UI identities/references.
- Queue revisions use timestamp/UUID tokens, including edits to pending inserts. An acknowledgement cannot clear a later edit/delete.

## Sync lifecycle

- A `SyncSession` owns a connection-specific lease; rejected attempts do not release another session's lease. Every await validates task cancellation and the currently selected connection.
- `RecordService.sync` propagates fetch failures. A caller using `synchronize` supplies a validated complete collection or explicitly declares a delta.
- Missing remote rows never authorize deleting cached records. Pending updates missing from a complete snapshot remain conflicts. Delta writes require `remoteLookup` to validate the individual current record, not an assumption based on delta absence.
- Local updates/deletes retain their prior server baseline. Observed competing remote modifications stop sync and retain pending work. HTTP 404 is idempotent success for an already-absent delete.
- Successful POSTs are acknowledged independently. `sync_uploads` persists intent before POST and a receipt before local acknowledgement. A failed local commit can recover the receipt after reopening without another POST.
- Transport/decode/cancellation failure after POST may hide server acceptance: retry stops with `ambiguousUpload`. Definite 4xx rejection permits retry. `confirmCreatedRecord` requires independently verified server identity; never match by name or blindly resend.
- HTTP status is checked before JSON decoding. Cancellation cancels the Moya token and resumes the continuation exactly once.

## Database ownership

- `Database.live(name:directory:)` permits an explicit temporary directory for tests. Account switches release the selected connection before opening another; failure cannot keep using the old account.
- Filenames must be basenames, not traversal paths. `deleteDB` removes only the named file and sidecars; `deleteAllDBs` requires the explicit owned filenames. It never scans Documents.

## Limits

- The API changes are intentional and have no legacy shim/migration. Existing pending updates without a reliable baseline fail closed; damaged data is not reconstructed.
- Global Dependencies remains process-wide. Consumers must own account generations and immutable request credentials/origins; the library validates connections, not user identity.
- Client comparisons are not a server-side compare-and-swap. A strict guarantee against another writer between GET and PATCH/DELETE requires server conditional writes; exactly-once POST under response loss requires server idempotency or independent confirmation.
- Filename-scoped removal is not authorization to reset production data. Tests use only UUID-owned temporary directories.
