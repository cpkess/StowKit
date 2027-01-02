# StowKit release plan

In development · [2.0 Release Candidate 2 (24)](releases/v2.0.0-rc.2.md)

Published prerelease · [2.0 Release Candidate 1 (23)](releases/v2.0.0-rc.1.md)

Scope · A private household archive on a Mac, with iCloud Drive for intake and optional CloudKit sync. Release order reflects priorities. Dates depend on verification.

## Product goals

Drop a document into iCloud Drive from any device. One designated Mac reads, organizes and indexes it. Review uncertain decisions, correct mistakes once and find the original years later. Keep setup short and make every optional service easy to turn off.

## Milestones and acceptance criteria

| Release | Planned work | Ready when |
| --- | --- | --- |
| **2.0 Beta 6** | Smart filenames, folder templates, learning from corrections and similar-document review | The four checks below pass on a representative test library. |
| **2.0 Beta 7** | Email intake starting with a dedicated mailbox, scanner improvements, splitting, merging, page rotation and blank-page removal | Mail retries never double-import an attachment. Users can inspect split boundaries and recover originals. |
| **2.0 Beta 8** | Structured filters, custom fields, semantic search, profiles for people, vehicles, accounts and properties | A saved query finds the expected documents by amount, date, field and relationship. Search remains useful with models off. |
| **2.0 Beta 9** | Scheduled backup, guided restore, library health, processing history, undo and storage consolidation study | Restore on a clean Mac and reconcile checksums, metadata, rules, saved views and manual edits. Demonstrate recovery after interruptions. Keep independent originals until consolidation is proven safe. |
| **2.0 Release Candidate** | Simplify onboarding and settings, improve performance and accessibility, verify migration | Complete the cutover checks below and test the signed installer on a clean Mac and as an upgrade. |
| **2.1** | Spotlight, Shortcuts, Finder actions, Reminders and processing host reliability | Opt-in integrations respect privacy settings. Queued work resumes after restart, sleep and network loss. |
| **2.2** | Native iPhone and iPad companion | Scan, search, review, share and access selected originals offline. Test private and household permissions on separate devices and accounts. |
| **2.3** | Ask Your Library, version comparisons and financial reporting | Answers cite documents and pages. Calculations use verified amounts and disclose missing evidence. |

## Release candidate checklist

1. **Settings and setup** · Replace the five tabs with searchable categories, simplify scan setup and preserve folder preferences. Keep backup controls available through File.
2. **Usability checks** · Verify keyboard navigation, VoiceOver, small windows, first launch, restored copies and upgrades from Beta 9.
3. **Performance and migration** · Run the search benchmark and complete the cutover checks below. Measure imports and recovery separately from search.
4. **Distribution** · Verify a signed universal installer and an in-app upgrade on the beta channel before considering stable distribution.

## Beta 9 delivery checklist

1. **Implemented** · Snapshot the archive, verify each original and save independent full backups on demand or on a daily or weekly schedule while open.
2. **Implemented** · Preview and restore into a separate local library. Keep sync and intake off there. Reject incomplete or corrupted input and test cancellation.
3. **Implemented** · Check local files, distinguish cloud records, retain a bounded processing history and undo the latest automatic filing when unchanged.
4. **Storage decision** · Keep independent originals. See the [storage study](STORAGE_ARCHITECTURE.md#beta-9-storage-review).
5. **Remaining validation before stable release** · Test a separate Mac, scheduled backups to a removable encrypted drive, interrupted transfers and large cloud libraries. Measure disk use and verify recovery before any cleanup.

## Beta 8 delivery checklist

1. **Implemented** · Combine amounts, document dates, a custom field, relationships and text in saved views. Rebuild the search cache from the archive.
2. **Implemented** · Search and edit custom fields, include them in manifest.json and sync changes through the document journal. Verified field edits, removal and search in an isolated production zone. Test guided restore in Beta 9.
3. **Implemented** · Offer optional English word expansion and sentence similarity. Preserve quoted phrases and ordinary search when the sentence model is unavailable. Measure relevance with a representative archive.
4. **Implemented** · Browse household profiles, assign kinds and search linked documents. Verify navigation, long lists and accessibility with a representative archive.
5. **Verified on a snapshot** · Rebuild the search index and reopen a Beta 7 archive with unchanged document metadata, counts and saved views. See [validation](VALIDATION.md) for distribution checks.

## Beta 7 delivery checklist

1. **Implemented in development** · Select PDF pages, merge, rotate, reorder, split and exclude blank candidates. Keep originals. Check the results with real scanner output before release.
2. **Experimental** · Poll one dedicated Apple Mail mailbox. Stage supported attachments in the watched folder. Verified a live iCloud Mail PDF and repeat checks on one Mac. Delivery from another device remains to be tested.
3. **Distribution** · See the [validation log](VALIDATION.md) for build and update checks.

## Beta 6 delivery checklist

1. **Implemented in development · Processed file names.** Offer original names and date, correspondent and title presets. Preserve extensions, protect sensitive PDFs and move XMP companions with their documents. Use the same logic for intake, edits and library reprocessing.
2. **Implemented in development · Folder templates.** Keep Collection as the default. Offer nested year and correspondent layouts with preview, safe path components and collision handling. Evaluate custom field ordering after testing the presets.
3. **Implemented in development · Learn from corrections.** Start with repeated manual corrections. Propose a rule showing the examples and affected documents. Require approval before activation. Support dismissal, disabling and an opt-in review of previously filed records. Never learn from unconfirmed model guesses.
4. **In progress · Similar documents.** Review matching text and differing numbers. Automated signature comparison and testing on a representative library remain open. Keep both by default. Never delete automatically.

## Cutover from Paperless-ngx

- Test a representative export in a separate archive. Report unsupported fields and files before import. Compare counts, original hashes, dates, tags, notes, links and saved text afterward. Keep the source export.
- Exercise online-only iCloud files, offline edits, interrupted moves, conflicting copies, repeated processing and a missing model server. Verify what happens when a second Mac connects.
- Run an independent backup and restore drill before retiring the previous system. Treat sync and backup separately.
- Check keyboard navigation, VoiceOver, setup from scratch, batch performance and a large library. Record tested systems, outstanding issues and test evidence in [Validation](VALIDATION.md).

A web administration console, enterprise permissions and a general public API are outside the current household roadmap. Revisit if a concrete workflow requires them.
