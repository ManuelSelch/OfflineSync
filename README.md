# OfflineSync

- Swift local-record persistence, pending-operation tracking and remote synchronization using SQLite and Moya.
- Products: `OfflineSyncCore`, `OfflineSyncServices` through the `OfflineSync` library product.
- [Sync/storage contracts and limits](docs/sync.md).

## Verification

```sh
swift test
```

- Tests use fresh temporary SQLite files, restored global dependencies and stubbed HTTP only. Run serially: the Dependencies registry is process-global.
- The businessToGo Time app consumes this checkout locally and owns additional app integration tests. Keep this package's tests outside the app pipeline; run the command above manually.
- Changes here are committed independently from app integration/wiring changes. No published release or backward-compatibility migration is implied by the local API changes.
