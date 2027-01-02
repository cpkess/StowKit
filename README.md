# StowKit

[Release plan](docs/ROADMAP.md) · [RC 2 release notes](docs/releases/v2.0.0-rc.2.md) · [RC 1 release notes](docs/releases/v2.0.0-rc.1.md) · [Beta 9 release notes](docs/releases/v2.0.0-beta.9.md)

StowKit is a native macOS archive for household documents. Save a scan to iCloud Drive from your phone, let one Mac read and file it, then find it by searching for words on the page. You can also use a local folder or import files directly. No separate server is required.

**This guide describes StowKit 2.0 Release Candidate 2.** Beta 9 and earlier use the previous settings tabs. The [published v1.6.1 DMG](https://github.com/cpkess/StowKit/releases/tag/v1.6.1) has a different setup flow and moves successfully imported scan-folder files to Trash. Beta 8 adds advanced filters, household profiles, custom fields and optional on-device search suggestions. Back up your archive before trying the release candidate.

## Navigate Settings

Press **⌘,** to open Settings and **⌘F** to search. Return selects the matching category. Escape cancels the search. Both return focus to the sidebar so you can use the arrow keys immediately. With VoiceOver on, **⇧⌘L** repeats the current category without moving focus.

## Processed filenames and folders

**Settings → Processed Files → Names and document details** adds **Year**, **Collection → Year** and **Sender → Year**. **File name** can keep the current name (default), use the document title, or add the document date and optionally the correspondent. For example, a processed scan could become `Vehicles/2026/2026-05-04 - Example Insurance - Renewal.pdf`. Names are visible to anyone sharing that folder.

Existing files keep their names until a matching edit or reprocessing. Preview the proposed paths with **Reprocess Library…**. A conflicting filename gets a unique suffix during filing. Protected PDFs with private details keep their current names. Choosing **Keep current filename** stops future automatic renames and leaves earlier renames in place.

### Learn from filing

Open **Settings → Filing Rules → Learn from Filing…** to check for patterns on this Mac. Three different documents with the same sender, document type and single collection choice can suggest a rule. The default check uses changes you make to collections, including bulk edits. Turn on **Include reviewed documents with saved collection choices** for this check to consider older reviewed records with protected collections, including imported choices. Mixed choices can prevent suggestions.

Expand **Review examples** before choosing **Create Rule** or **Dismiss**. An approved rule checks the sender and, when available, document type. It leaves manual edits intact and does not mark a document reviewed. The match count includes documents with matching details, even if a protected field would prevent a change. Existing records stay as they are unless you run rules or refresh suggestions. Disable a rule with its checkbox in Settings. Dismissal hides that sender, type and collection combination on this Mac.

### Review similar documents

Use **File → Find Similar Documents…** to compare saved text outside Trash. **Open Copy** opens a separate copy. **Show** takes you to the record. Both files stay in the archive. No document data goes to an AI service for this check.

The percentage measures overlap in a sample of three-word phrases. **Numbers differ** can indicate a different bill, a revision or a recognition error. Check actual amounts, pages and signatures yourself. The comparison skips short or missing text, samples long documents and caps common phrases and the number of pairs. It can miss duplicates or flag two unrelated copies of the same form.

## Set up automatic imports

1. Pick one Mac to process scans. In Finder, create a dedicated folder such as **iCloud Drive → StowKit Inbox**. Anyone with access to that folder can see the files it holds.
2. In StowKit, open **Overview → Set Up Folder… → Choose Folder…**. Select the folder, check the number of existing files and the destination archive, then review **Processed folder** before clicking **Start Importing**. If upgrading from 1.6.1, reconnect the scan folder once. Beta 1 and Beta 2 connections carry over.
3. Optionally enable **Open StowKit at login** under **Settings → General**. Closing the window leaves StowKit running. If the Mac is asleep, signed out, or StowKit has quit, new files wait until the app runs again. Connect the folder on just one Mac so two computers don’t try to move the same scan.
4. On iPhone or iPad, open the folder in Files and choose **Scan Documents**, or save a PDF, JPEG, PNG or HEIC there from any device. Put files directly in the folder. StowKit skips subfolders, hidden files and symbolic links.
5. Check **Overview** for the last arrival and any files that need attention. The menu bar offers **Check Now** and **Pause Imports**. **Settings → Scan Folder & Mail** lets you inspect problems, retry, change folders or disconnect.

### Choose where processed files go

Open **Settings → Processed Files → Processed folder → Choose Folder…**. Select or create the exact destination, such as **iCloud Drive → Filed**. It must be different from the scan folder and outside the managed archive. Everyone with access to the destination can see the files moved there. Choosing a folder on this Mac can remove scans from other devices’ view in iCloud Drive.

**Open in Finder** shows the current folder. **Use Default** restores the `Processed` subfolder inside the scan folder. The default is created on the first successful move. Your choice is saved on this Mac for this archive. Changing it affects future moves, including retries, and leaves earlier copies where they are. Disconnecting the scan folder forgets both locations.

StowKit checks on startup and about every 30 seconds while active. iCloud delivery and downloads can take longer. Once a file has stopped changing, StowKit copies it into the archive, checks the source against the saved content and moves the source to the processed folder. That move appears on all devices sharing the folder. When a folder name or metadata depends on analysis, StowKit normally waits for that step. A document may still need your review. The archive and the processed folder keep independent files. On supported volumes they can initially share disk space. Syncing both locations can still use additional iCloud storage.

Identical files share one archive entry, even after a rename. Verified duplicates also move to that folder, with a unique name if needed. If the matching document is in StowKit Trash, restore it or move the source out of the scan folder. If the destination becomes unavailable, StowKit keeps the source in the scan folder. Reconnect the destination or choose another one and use **Retry** if needed. A verified archive entry stays available.

### Organize processed files and keep their details

Open **Settings → Processed Files → Names and document details**. New connections default to **Collection** and **In files when possible**. Older connections start with **None** and **Only in StowKit** so an upgrade won’t unexpectedly publish details in a shared folder. Changing the grouping alone leaves existing files in place. Use **Reprocess Library…** to apply the new grouping in bulk.

- **Collection** creates a folder such as `Filed/Insurance`. A document in several collections goes to the first alphabetically, once. Documents without a collection go to `Unfiled`.
- **In files when possible** adds a separate, reversible XMP block to eligible PDFs, JPEGs and PNGs. When that would risk existing metadata or change a protected document, StowKit saves a small XML file alongside the document, such as `Contract.pdf.xmp`.
- **In separate .xmp files** keeps document bytes unchanged and puts new details in a matching XMP file. **Only in StowKit** leaves new details in the library. Keep existing pairs together when moving or renaming them in Finder.

Anyone with folder access can read these details. Signed, encrypted and form PDFs keep their original bytes. By default they go in `Protected` when grouping is on, and new sidecars contain only a format version, ID and fingerprint. **Include details for protected PDFs** makes filing details readable without a password. **Include summaries and names found in the text** is a separate choice. Both are off by default.

Use **Settings → Storage & Search → Recover Details from Files…** to inspect a folder before restoring missing documents, updating existing metadata or reconnecting a separated sidecar. Download online-only files in Finder first. See the [format and recovery guide](docs/DOCMETA.md).

### Reorganize the whole library

1. In **Settings → Processed Files**, check the processed folder and **Group files by**. Select **Collection** for a folder per collection.
2. Under **Library updates**, choose **Reprocess Library…**. StowKit checks all documents outside Trash, including those outside the current search. It matches by file content, including renamed files. No files move during preview.
3. If files are still in an old destination, choose **Include Previous Folder…** and select that folder. Matching files will move from it. If iCloud files are downloading, choose **Check Again** when ready.
4. If some documents were archived before you had a processed folder, enable **Create missing copies** to place verified copies of their originals in the current destination. This can use additional storage. A file with changed content is a different document. Review missing items before proceeding.
5. Leave **Also reread every document** off for a quick reorganization based on saved details. Enable it to queue fresh text extraction and suggestions as well. It replaces searchable text, can download originals and can take time. Manual filing choices are protected.
6. Choose **Apply Changes**. Check the result for any skipped files. Stopping keeps completed moves and jobs already queued.

**Keep processed files in sync with edits** is on by default. On the processing Mac, changing a collection from Home to Vehicles moves the verified file and matching companion into Vehicles when collection grouping is selected. This also works after bulk edits. The filename stays the same unless a collision needs a suffix. Protected documents keep their privacy rules. Pausing imports pauses automatic updates. Moving a record to Trash does not delete its processed files.

Automatic updates look in the current destination only and never recreate absent files. Use the library-wide preview to bring over a previous folder or recreate missing copies. Existing duplicate files are kept, and empty folders can remain.

## Apple Mail and PDF scans

Create one top-level mailbox named **StowKit** in a synced Mail account. On the processing Mac, connect a scan folder and enable **Settings → Scan Folder & Mail → Apple Mail**. Keep Mail open. Existing and new messages in that mailbox are eligible. Move a message there to import supported PDFs and attached images. The scan folder, archive and optional model settings apply to these attachments. Check who can access them first.

Select ordinary PDFs and choose **File → Organize PDF Pages…** to reorder, rotate, exclude pages or split and combine scans. Only the new copies enter the import queue. See [Beta 7 instructions and limitations](docs/releases/v2.0.0-beta.7.md).

## Other ways to add documents

- Use **⌘N**, **Import Files…** or drag files from Finder. These actions leave the source files where they are.
- Use **Share → StowKit** for PDFs, images or web pages. Enable the sharing extension in System Settings if needed. Web pages load without your browser sign-ins and are saved as PDFs. Shared items wait for a personal archive when a shared household is open.
- **File → Import from paperless-ngx…** accepts a document exporter folder. It reads originals, saved text, titles, dates, senders, types, tags, notes and supported amount and due-date fields. Imported details are protected from automatic suggestions. The importer has been tested with fixtures. Keep your original export and verify the results before switching.

## Review, file and find

**Inbox** holds documents that need a decision. Clear matches can be filed automatically. Use **Changes** to preview a proposal, then **Use Suggestions & Next** (⌘↩), **File in…** or **Mark Reviewed & Next** (⌥⌘↩). Use ⌘[ and ⌘] to move between items. **Organize Inbox…** (⇧⌘I) applies the changes you approve to checked rows. Scans, uncertain matches and edited documents start unchecked.

**Settings → Filing Rules** lets you automate repeat filing. For example, match a utility provider in the document text, add the bill to a collection, tag it and mark it reviewed. Rules take precedence over suggestions and preserve fields you edited. Rules and saved views stay on the Mac where you created them.

**Overview** (⇧⌘H) searches the archive and shows recent arrivals, collections and items needing attention. Press **⌘F** to search within a view or **⇧⌘F** to widen the search. Filters still apply and Trash is separate. Try word prefixes such as `refrig warranty` or quote a phrase such as `"renewal date"`. **Filter** and **Save View…** help you reuse frequent searches.

- Select a result to preview it. **View Text** shows extracted text. **⌘O** opens a separate copy. Edits to that copy stay outside the archive.
- Edit details directly, or select several documents to change them together. **People & Things** and **Related** connect records mentioning the same names.
- **Upcoming** lists overdue documents and those due or expiring within 90 days. **Add Reminder** creates an Apple Reminders entry only when requested.

## Apple Intelligence and text recognition

StowKit uses readable PDF text and Apple Vision for scans. When the first read is weak, StowKit can try adjusting contrast, enlarging small print, reading overlapping sections and rotating the image. It compares results before saving text. On macOS 26 or later with Apple Intelligence available, the on-device model suggests details such as title, sender, tags, collection and summary. StowKit also looks for dates and amounts in the text. **Settings → Reading & AI** shows model availability. Built-in rules provide a fallback. Importing, text recognition, search and manual filing work without Apple Intelligence.

On macOS 26.4 or later StowKit adjusts the input to the installed model’s capacity, up to 32,768 UTF-8 bytes. For documents longer than 32 pages it samples the first 24 and last eight pages. Excerpt-based suggestions stay below the automatic filing threshold. Full-text search uses saved page text independently of this limit.

On macOS 27, when Vision returns a weak reading, Apple Intelligence can try transcribing the page image. **Check these pages against the original.** The model can invent names or numbers. StowKit flags model-read text for review and skips automatic filing based on it. Older builds may miss this warning on synced pages. Treat confidence labels as estimates.

Text extraction resumes from saved pages after interruption. **Retry** keeps completed pages. **Read Text Again** (⌥⌘R) restarts extraction from the original. **Suggest Again** uses saved text. Password-protected PDFs need an unlocked copy for text extraction. **Settings → Storage & Search → Rebuild Search Index** rebuilds search from saved data without rereading originals.

### Get help with difficult documents

In **Settings → Reading & AI**, choose **Difficult documents** to ask a model server for help when the built-in suggestion is uncertain, missing, based on rules or limited to excerpts. **Only when requested** keeps automatic imports on the built-in tools. **Every document** tries the server first for text suggestions. The default is **Off**.

1. Start an OpenAI-compatible server in [LM Studio](https://lmstudio.ai/docs/developer/openai-compat), [Ollama](https://docs.ollama.com/api/openai-compatibility), [Strata](https://github.com/annujk/strata/blob/main/docs/AI_SETUP.md) or another compatible app. Select the server in StowKit and check the base URL against the running server, including its port and `/v1`. Use HTTPS outside this Mac.
2. Enter an API key if required. Click **Find Models** and choose a model, or enter its exact ID. For poor scans, enable the vision option and choose a model that accepts images. Leave **Vision model** blank to reuse the main model if it supports images.
3. Click **Test with Sample Document** and then **Save Settings**. The test uses fictional data. The settings apply to this archive on this Mac.
4. Select existing documents and choose **File → Suggest with Configured Model** to use saved text. If the text itself is wrong, **File → Reread with Vision Model…** asks for confirmation, sends every page image of the selected documents and rebuilds their text. Check names, totals and dates against the originals. **Read Text Again** uses the normal reading settings.

The server receives extracted text and collection names for suggestions. Page images require separate permission. In automatic modes the vision option sends weak pages, even for documents with good text on other pages. Use a trusted server and model because either can log or forward information. API keys are stored in Keychain. Built-in processing remains available if the server fails.

## iCloud, storage and backup

**iCloud Drive** delivers scans through a folder you choose. **Archive sync** is a separate option in **Settings → iCloud** for builds provisioned with CloudKit. It uploads originals, details and extracted text to iCloud. A new archive stays local until you enable sync. A previously connected archive reconnects automatically unless paused. An empty Mac can join a single existing private archive. StowKit does not merge different archives. Household sharing across Apple Accounts remains experimental.

**Remove Download** frees a local copy of a verified cloud original. **Download Now** fetches it again. Automatic eviction and cloud thumbnails remain unfinished. The sidebar shows sync status. Check **Settings → Storage & Search** for disk usage and the exact archive location. The default location is under the app’s Application Support directory.

```text
~/Library/Containers/com.stowkit.app/Data/Library/Application Support/StowKit/
    Library.store           Metadata, page text and jobs, with SQLite sidecars
    Originals/AB/UUID.pdf   Read-only originals
    Staging/UUID/           Recovery receipts and copies
    Thumbnails/UUID.png     Regenerable thumbnails
    Search/Search.sqlite    Rebuildable full-text index
```

**Trash** is recoverable. Permanent deletion propagates to Macs using the synced archive and can prevent an identical file from being reimported. Separate copies in the scan folder remain there. Keep an independent backup. **File → Export Archive…** (⇧⌘E) writes documents outside Trash, extracted text and JSON/CSV manifests to a folder, checking each copy against its original. Review any failures.

Use **File → Backup & Restore…** for a full backup including Trash. Choose a private folder on an encrypted drive. Each backup is an unencrypted copy. Daily and weekly schedules run while StowKit is open. Older backups remain until you remove them.

Choose **Restore Separate Copy** to verify the backup and open a local library with sync and intake disabled. Use **Return to Main Library** when finished. See the [recovery guide](docs/releases/v2.0.0-beta.9.md#practice-a-restore) for what carries over.

By default, document reading runs on this Mac. Review **Settings → Reading & AI** before enabling an optional model server. Folder sharing, archive sync and exporting each have separate destinations. Check who can access them before adding sensitive records.

## Build and test

The deployment target is macOS 14. Use Xcode 27 for the current SDK, including image transcription. Open `StowKit.xcodeproj`, select **StowKit → My Mac** and press ⌘R. Xcode resolves Sparkle for app updates. The default build is sandboxed and ad-hoc signed, with no CloudKit container or development team required. It uses the app’s normal bundle identifier, so use an isolated macOS account for development if you have a personal archive.

```sh
xcodebuild -project StowKit.xcodeproj -scheme StowKit -configuration Debug -derivedDataPath /tmp/StowKitDerived build
xcodebuild -project StowKit.xcodeproj -scheme StowKit -configuration Debug -derivedDataPath /tmp/StowKitDerived -destination 'platform=macOS' test
```

**Product → Test** (⌘U) runs hosted XCTest with temporary archives and generated fixtures. Coverage includes import recovery, folder handling, text recognition, filing, search, migration and sync using a simulated transport. Beta 1 also passed live tests on one Mac with an online-only iCloud Drive PDF and two isolated local stores syncing through private Production CloudKit. Delivery from another device and sharing across two accounts remain unverified.

See the [product review](docs/PRODUCT_REVIEW.md), [validation and benchmark results](docs/VALIDATION.md), [architecture](docs/ARCHITECTURE.md), [iCloud architecture](docs/ICLOUD_ARCHITECTURE.md), [storage design](docs/STORAGE_ARCHITECTURE.md) and [iCloud setup and live checks](docs/ICLOUD_SETUP.md).

## Releases

[Download 2.0 RC 2](https://github.com/cpkess/StowKit/releases/tag/v2.0.0-rc.2) or use **Check for Updates…** in RC 1. Back up before upgrading. The stable update feed stays on the latest stable release.

[v1.6.1](https://github.com/cpkess/StowKit/releases/tag/v1.6.1) is a Gamergrams Developer ID signed, Apple-notarized DMG for macOS 14 or later on Apple Silicon and Intel. It uses Production CloudKit, includes the sharing extension and updates from GitHub releases. It was tested on one Mac. Several 1.5 features still need real-archive checks. Macs on 1.4 or earlier can stall on 1.5 document fields until updated. Read the [1.6.1 release notes](docs/releases/v1.6.1.md) for limitations.

Earlier releases include [v1.6.0](docs/releases/v1.6.0.md), [v1.5.0](docs/releases/v1.5.0.md), [v1.4.0](docs/releases/v1.4.0.md), [v1.3.0](docs/releases/v1.3.0.md), [v1.2.0](docs/releases/v1.2.0.md), [v1.1.0](docs/releases/v1.1.0.md), [v1.0.0](docs/releases/v1.0.0.md), [v0.6.0-alpha.2](docs/releases/v0.6.0-alpha.2.md), and a device-restricted alpha.1.

The following command packages an already signed build without changing its signature.

```sh
scripts/package-dmg.sh /path/to/StowKit.app 1.6.1 build/releases
```

The script creates and verifies a compressed DMG with an Applications link and a SHA-256 sidecar. For Developer ID signing, Production configuration and notarization, see the [distribution workflow](docs/DISTRIBUTION.md).
