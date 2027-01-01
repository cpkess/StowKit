# StowKit product review

**Scope** · Released 1.6.1 compared with 2.0 Beta 1. Reviewed on macOS 27.0.1 with Xcode 27.3. See the [setup guide](../README.md) and [verification record](VALIDATION.md).

## The most important change

Make a single scan the unit of success. Someone saves a PDF in Files, sees it leave the scan folder, searches for a phrase on the page and finds the right document. They should only have to open Inbox when a decision is needed.

The strongest parts of the existing app are immutable originals, resumable reading, offline search and the ability to correct the result. The weakest part was the handoff between them. The folder was buried in Settings, successful scans went to Trash, and someone checking the result had to understand the difference between a scan folder, the Inbox and iCloud sync. A user could finish setup without knowing which Mac was responsible for processing or whether the system model was available.

### The intended experience

1. **Choose one Mac.** Leave StowKit running there. Opening at login is optional. The Mac needs an active user session and time awake to work. Files can arrive while it sleeps.
2. **Connect one dedicated folder.** In Overview choose **Set Up Folder…** and create or select a folder in iCloud Drive. Confirm what is already in it and which archive will receive those files. A local scanner folder works too.
3. **Scan from anywhere.** Save a PDF, JPEG, PNG or HEIC directly into that folder. After verifying the copy, the Mac moves the source into `Processed` within the same folder. The move is visible to everyone with access to the folder. The archived copy stays separate.
4. **Check the outcome.** Overview shows the most recent arrival in this session, processing activity and any files left behind. A file in `Processed` has reached the archive. Text recognition, filing and cloud sync can finish later. Search works on the saved text. Open **Inbox** for uncertain decisions.
5. **Add automation gradually.** When the same sender recurs, make a filing rule on the processing Mac. Enable archive sync separately if other Macs should browse and edit the library.

## Findings and changes

| Priority | What could go wrong in 1.6.1 | What changed in this checkout |
| --- | --- | --- |
| Critical | A single saved folder could feed another archive after a household switch. The Share extension also had no destination picker. | Each folder and pause setting belongs to an archive on this Mac. The old unscoped bookmark requires one explicit reconnection. Imports wait for archive resolution and write access. Share copies wait while a shared household is active. |
| Critical | The watcher could dispose of a source by filename after it changed, or leave a successful import waiting for processing if cleanup failed. | The watcher waits for a quiet interval, requests missing iCloud downloads and coordinates the final move. It checks timestamps, size and the full content digest against the committed original. Processing starts even if the move fails. It keeps the source on failure and reports the reason. |
| High | An exact duplicate could refer to an evicted original, a document in Trash or a previously deleted record. A positive import message could be misleading. | Verified local copies can be restored from identical bytes. Unverified remote originals require a verified download. Trashed duplicates and known permanent deletions stay in the source folder with instructions. A permanent deletion currently prevents reimport of identical bytes. |
| High | An existing archive could become mixed up with a second archive or a stale local cache. | Launch and manual connection use the same archive selection policy. New archives stay local until sync is enabled. Existing bindings reconnect, and an empty Mac can join the one existing private archive. Ambiguous archives remain separate. Old cache cleanup checks actual file bytes and outstanding work. |
| High | A poor scan could supply a plausible but invented date, amount or collection. Bulk rules could bypass review. | A page transcribed by a model, or a scan that yielded too little usable text, blocks automatic metadata and rule changes. New sync payloads carry model-read warnings. Applying rules to existing documents uses the same gate. Punctuation alone cannot satisfy an all-words rule. |
| High | Accepting suggestions could replace earlier corrections. A batch could change before the user approved it. | The review card previews the exact proposed changes. Batch choices are tied to the rows reviewed and checked again at save time. Scans, low-confidence rows and edits start unchecked. Reanalysis is separate from batch confirmation. The detailed inspector retains an explicit override. |
| High | Different files with identical OCR could share one cloud text asset. Deleting one could remove text needed by the other. | New nonempty text uploads include their original's content identity. Older readers can decode the same page array. Stale text arriving after a known permanent deletion is ignored. Existing cloud assets were left unchanged. |
| Medium | The first window showed several competing panes, default collections and controls before anyone had added a document. | Overview uses the space beside the sidebar. First launch emphasizes the folder, direct imports and Paperless migration. Returning users get archive search, recent records and review shortcuts. Browsing keeps the three-pane layout. Settings separates imports, sync, rules and archive management. |
| Medium | A wide search could silently narrow when restored. Navigation could carry unrelated filters into the next task. | Saved views retain their search scope. Switching sidebar destinations clears stale filters. Opening an Overview result keeps the query. Trash stays separate. |

### What the Mac does with Apple Intelligence

The app prefers a PDF's embedded text and uses Vision for scans. On macOS 27, if recognition produces little usable text, the on-device model can try reading the image. A model transcription remains marked for human review. Typed document analysis extracts proposed details, including title, sender, dates, amount, entities, tags and collection. The code checks quoted evidence, names, dates and amounts against the text before accepting them. A match in the text does not prove a date is the right deadline or an amount is the total.

The previous fixed first-eight-page sample could miss an ending. On supported systems the new provider budgets input for the installed model, up to 32,768 UTF-8 bytes before fitting. Long records include the beginning and ending. Excerpt-based suggestions stay below the automatic filing threshold. A separately written filing rule can still match trustworthy text beyond the model excerpt. Full-text search uses the saved pages independently. When the model is unavailable or declines a task, built-in rules can still help.

**Design judgment.** Keep classification explainable. Treat a collection, an upcoming date or a payment total as a suggestion with evidence. Avoid giving a language model authority to delete a source or create a reminder. The user still chooses whether to add a reminder. Accuracy should be measured on representative scans before lowering thresholds.

## Remaining work, in order

1. **Prove delivery across real devices before rollout.** Use a dedicated test folder and throwaway signed test library. Save an iPhone scan with the Mac asleep. Wake it, close the window, check the menu bar, wait for the download and verify the bytes in `Processed`, the search hit and the filing result. Repeat after logout and login with the login item approved. Try a conflicting edit and a lost folder permission. A real online-only iCloud Drive PDF passed the download, filing, search and move checks on one Mac. That run did not measure delivery from another device, App Nap or login-item approval.
2. **Make ownership visible across Macs.** The chosen folder is local configuration. There is no exclusive lease. Enabling two Macs on the same folder risks racing moves or separate archives. Add a visible processing-Mac name and an explicit transfer procedure before enabling automatic setup on multiple Macs. Other synced Macs can still analyze records missing metadata after a grace period. Rules and saved views remain per Mac.
3. **Protect older synced libraries.** Test mixed versions and shared household permission changes on separate accounts. Legacy shared text blobs need a reference-aware cleanup or migration before relying on permanent deletion across those records. Older peers may omit the model-read flag. Sync propagates deletions. Keep independent backups and verify exports.
4. **Improve recovery and daily feedback.** The last-arrival display is session-only. A short, persistent activity history with file, time, destination, reader, rule and error would explain what happened after a restart. A direct link from a search snippet to the matching page and the ability to inspect the supporting lines for dates and totals would save repeated preview work. Provide a single place to retry failed reading jobs.
5. **Verify the migration path before replacing Paperless.** The current importer handles exported originals, metadata and saved text from generated fixtures. Validate real export variants in a copy, inventory unsupported files and fields before import, and reconcile record counts, checksums, tag mappings and failures afterward. Preserve the source export. The existing readable export is useful for recovery, but a tested full restore including local rules, saved views and protected edits remains a separate goal.
6. **Measure scale and storage.** Time startup, background indexing and rule application with a large archive. Archive-wide rules still perform per-document work on the main actor. Include iCloud Drive's processed copies in storage guidance, since the archive usage meter only measures StowKit-managed files. Avoid an automatic cleanup schedule until users explicitly choose one.

## Where to inspect the implementation

- [Application lifetime and settings](../StowKit/App/StowKitApp.swift), [launch and switching](../StowKit/Cloud/CloudSetup.swift), [library orchestration](../StowKit/App/LibraryStore.swift)
- [Overview](../StowKit/Features/Library/HomeView.swift), [setup](../StowKit/Features/Library/ProcessingSetupView.swift), [folder options](../StowKit/Features/Library/InboxFolderSettingsView.swift)
- [Folder loop](../StowKit/App/InboxFolder.swift), [file checks and moves](../StowKit/Services/InboxFiles.swift), [import and recovery](../StowKit/Services/DocumentImporter.swift)
- [On-device provider](../StowKit/Intelligence/AppleFoundationModelProvider.swift), [filing policy](../StowKit/Intelligence/DocumentUnderstanding.swift), [batch review](../StowKit/Persistence/ArchiveRepository+InboxBatch.swift)
- [Archive selection](../StowKit/Cloud/ArchiveResolver.swift), [cloud transport](../StowKit/Cloud/CloudKitArchiveTransport.swift), [deletion markers](../StowKit/Persistence/ArchiveRepository+Deletion.swift)
