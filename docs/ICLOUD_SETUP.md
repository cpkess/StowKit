# iCloud setup and live acceptance

**2.0 Beta 1 · January 1, 2027.** A real online-only iCloud Drive PDF and a private Production CloudKit round trip passed on one Mac. The latter used two isolated stores and generated data in the Gamergrams `iCloud.com.stowkit.app` container. The test zone and scan-folder fixture were removed. **Two-account household sharing and two-Mac acceptance remain unverified.** See [validation](VALIDATION.md).

## Scan folder or archive sync

The beta can import from a user-selected iCloud Drive folder without a CloudKit container. Follow [automatic import setup](../README.md#set-up-automatic-imports) for that workflow. The provisioning steps below are for syncing the archive itself. A previously connected archive can reconnect automatically. Use an isolated test account for these checks.

## Provision a development build

1. Sign in again under Xcode → Settings → Apple Accounts. Choose the Apple Developer Program team that owns StowKit. CloudKit requires an active program membership; a free Personal Team is insufficient. See [Apple's CloudKit encryption sample prerequisites](https://github.com/apple/sample-cloudkit-encryption).
2. Register or select a bundle identifier and an iCloud container owned by that team. Enable the CloudKit service for the app identifier and associate the container. The example's `com.stowkit.app` and `iCloud.com.stowkit.app` are defaults, not proof of ownership. Follow [Apple's iCloud configuration instructions](https://developer.apple.com/documentation/xcode/configuring-icloud-services).
3. Copy `Config/iCloud.xcconfig.example` to `Config/iCloud.local.xcconfig` (ignored by Git). Set `DEVELOPMENT_TEAM` and `STOWKIT_CLOUD_CONTAINER`. If the registered app ID differs, also set `PRODUCT_BUNDLE_IDENTIFIER`. Changing the bundle identifier gives the sandbox a different local archive; it does not migrate existing documents.

   The override uses `Config/StowKitCloud-Info.plist` for custom bundle keys; `INFOPLIST_KEY_` overrides alone did not emit these keys on Xcode 27. After changing the Info.plist source, use a fresh derived-data directory or clean build and inspect the resulting bundle.

4. Build the app target with the local override and allow Xcode to obtain signing assets:

```sh
xcodebuild -project StowKit.xcodeproj -scheme StowKit \
  -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath /tmp/StowKitCloud \
  -xcconfig Config/iCloud.tests.xcconfig -allowProvisioningUpdates \
  -allowProvisioningDeviceRegistration build
```

5. Inspect the app's embedded provisioning profile and actual signed entitlements. The app ID, team, container, CloudKit service, and `Development` environment must match. The environment in Info.plist must match the signed entitlement. Do not add an entitlement by ad-hoc resigning an unprovisioned app.
6. Sign into iCloud in macOS System Settings. This is separate from Xcode's developer account. Launch the signed app and check **Settings → iCloud**. To enable sync for a new archive, choose **Keep Archive in iCloud…** and review the upload before confirming.

Use a separate macOS test user containing only generated fictional documents for acceptance. Keep an offline backup of any existing archive before migration. Enabling iCloud uploads the entire active archive, including Trash and saved extracted text. Sharing grants access to the entire household zone, not selected collections.

The override is applied by the command above; copying the file alone does not configure Xcode's Run action. To use Run with cloud signing, assign the local configuration file to the app configuration in Xcode and confirm the resolved signing settings. Keep personal team settings out of the shared project.

### Running the tests against a provisioned build

`iCloud.local.xcconfig` sets `CODE_SIGN_ENTITLEMENTS` and `INFOPLIST_FILE` for every target, so
the hosted test bundle also requests iCloud entitlements. `com.stowkit.tests` is not registered
for the container, and profile creation fails before anything compiles. Use
`Config/iCloud.tests.xcconfig`, which scopes both settings to the app target:

```sh
xcodebuild -project StowKit.xcodeproj -scheme StowKit -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath /tmp/StowKitProvisionedTest \
  -xcconfig Config/iCloud.tests.xcconfig -allowProvisioningUpdates test
```

The test host is then signed with real Development iCloud entitlements and the App Sandbox,
which is the configuration ordinary Debug runs do not cover. Everyday testing does not need it.

## Development schema

The explicit transport uses these record types in a custom `StowKit-<archive UUID>` zone:

| Type | Fields |
| --- | --- |
| `StowMetadata` | encrypted `metadata` bytes; encrypted `operationID` string |
| `StowChunk` | `asset` CKAsset; encrypted `digest` string |
| `StowOriginal` | encrypted `manifest` bytes |
| `StowText` | encrypted `textHead` bytes |
| System zone-wide share | invitation-only CKShare |

Exercise every type in Development and inspect the resulting schema in CloudKit Console. Encrypted fields must be created as encrypted fields from the start; an existing ordinary field cannot simply be made encrypted later. See [Apple's encryption sample](https://github.com/apple/sample-cloudkit-encryption). The app uses zone changes and exact record IDs; no application record-query indexes are required by the present transport. Metadata change requests deliberately exclude `asset` and `manifest`.

Keep schema experiments in Development. Before distributing a Production build, review and deploy the schema explicitly; changing the configuration's environment string alone does not deploy it. [Apple's schema deployment guide](https://developer.apple.com/documentation/cloudkit/deploying-an-icloud-container-s-schema).

## Required live acceptance record

Record app commit, macOS/Xcode versions, signing team, container/environment, test account roles, and results. Do not record passwords, keys, invitation URLs, or real document contents in Git.

- Owner uploads generated PDF and image fixtures, including an original larger than 8 MiB. Cloud manifests appear only after all chunks exist. Independently download and compare SHA-256 and size with the source.
- A second Mac on the same account discovers and opens the archive. Its local library and search receive metadata/text while its Originals folder remains empty. Measure actual network asset traffic on initial fetch, normal refresh, and token reset; source-code projection alone is not acceptance evidence.
- Download explicitly from the viewer, Quick Look, and Open Copy; verify identical bytes. Concurrent requests share one download. Stop the app/network partway through a large transfer, restart, and verify retained chunks resume safely.
- With the importing Mac offline, the second Mac can still fetch the uploaded original from iCloud.
- Create an invitation-only household share using the native panel. The owner chooses the recipient and sends the invitation. Accept on a different iCloud account and verify archive discovery, metadata/text catch-up, and explicit original retrieval.
- Verify read-only participants cannot publish changes, and read-write participants can. Edit separate fields offline on both Macs, then the same manually protected field. Confirm convergence and visible conflict alternatives with the correct document title. Repeat for Trash/Restore and membership removal.
- Import identical bytes under different filenames simultaneously. Verify one cloud document and retained local identity/path on each Mac. Independently create same-name collections and verify separate identities.
- Change account, revoke a participant, and remove the test zone. Confirm synchronization stops, pending local edits survive, and already downloaded originals are preserved. Revocation cannot recall copies a recipient already possesses.
- Exercise offline retries, retry-after/quota failures, and a lost save response. Confirm exact acknowledgments cannot clear newer edits and no error advances the incoming cursor past an unapplied page.
- Reopen a populated older archive after migration; verify original hashes, Trash, protected empty metadata, OCR checkpoints, text, and search. Verify the default unconfigured build still works locally without a network entitlement.

Do not call iCloud ready until these checks pass. Production rollout, a 50,000-document live CloudKit performance run, push delivery, and cloud thumbnails are separate outstanding work. Permanent deletion and manual eviction exist but have been verified only against the fake transport, not across two live Macs. Locally retained originals currently consume disk space indefinitely.

## Repeatable private-cloud smoke test

Quit StowKit before running this check. The runner has the same app identifier and quits automatically. Use a fresh directory outside Spotlight indexing and run the executable directly. Remove the generated app bundle afterward. Renaming it to `.app.disabled` can still leave it in app search. The test configuration applies the correct entitlements to each target.

```sh
work="$(mktemp -d /private/tmp/StowKitCloudCheck.XXXXXX)" || exit 1
smoke="$work/Verification.noindex"
xcodebuild -project StowKit.xcodeproj -scheme StowKit -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath "$smoke" \
  -xcconfig Config/iCloud.tests.xcconfig -allowProvisioningUpdates \
  SWIFT_ACTIVE_COMPILATION_CONDITIONS=STOWKIT_LIVE_VERIFICATION build
"$smoke/Build/Products/Debug/StowKit.app/Contents/MacOS/StowKit"
```

This special build runs automatically at launch, requires the Development environment, and exits after reporting `STOWKIT_LIVE: SUCCESS` or `FAIL`. It creates a fresh isolated archive and CloudKit zone, uploads 8 MiB + 137 generated bytes plus fictional text, and exercises the real transport with two local stores. The transfer fixture uses the PDF document type but is synthetic bytes; this verifies transport, not PDF rendering or OCR. It never starts the normal library or reads its documents. Both environments use a unique `StowKitValidation-<UUID>` zone outside normal archive discovery. The runner checks the account and removes its own zone before reporting success. Check the log for cleanup errors if the run fails. Do not distribute this special build. Build normally without the compilation condition for everyday use.

For an explicit Production smoke test, use a separate signing configuration with the installed Developer ID profile, Production environment, and both `STOWKIT_LIVE_VERIFICATION STOWKIT_PRODUCTION_VERIFICATION` compilation conditions. The second flag changes the environment guard to require Production. Use the per-target settings above and verify that the signed entitlement and Info.plist both specify Production. Never distribute this build. The distribution script clears both flags.

A successful run proves the tested private-cloud flow, not cross-account sharing, off-device availability, measured network-asset exclusion, or all interruption/quota cases in the acceptance checklist.

## Removing legacy test archives

Older verification builds left fictional archives in iCloud. `ArchiveMaintenance` (compiled only with
`STOWKIT_ARCHIVE_MAINTENANCE`, never distributed) removes them conservatively. It reads this
Mac's archive ID from the local database and never touches that zone. It deletes another zone
only if every document in it is fictional test data, and it reports without deleting unless
launched with `--delete`. Build it with a Production Developer ID xcconfig that includes
`Config/iCloud.local.xcconfig` and sets `SWIFT_ACTIVE_COMPILATION_CONDITIONS =
STOWKIT_ARCHIVE_MAINTENANCE`, quit StowKit, then:

```sh
open -W --stdout /tmp/maint.txt /path/to/StowKit.app            # dry run: lists what it would delete
open -W --stdout /tmp/maint.txt /path/to/StowKit.app --args --delete
```

In delete mode it also removes the runner's `CloudValidation/` fixtures and the local caches of
the zones it deleted. Never select zones by the picker's short name: on 2026-09-21 one of the three
listed "iCloud Archive" entries was the owner's own archive.
