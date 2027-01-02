# Portable document metadata, version 1

A document can carry an XMP packet inside the file or in a UTF-8 XML file beside it. Append `.xmp` to the full filename, including its extension. For example, `Lease.pdf` pairs with `Lease.pdf.xmp`. Both files can travel together without another copy of the PDF. Avoid renaming just one member of a pair in Finder.

## What travels with the document

The XML envelope uses `x:xmpmeta`, `rdf:RDF` and `rdf:Description`. Match fields by namespace URI `urn:uuid:50bd59ee-f5f7-4f29-a764-aba993def1e3`. The writer uses the prefix `docmeta`. Neither a product name nor a website is needed to identify the format.

| Fields | Contents |
| --- | --- |
| SchemaVersion, DocumentID, OriginalSHA256 | Version `1`, the writing library’s document UUID and the lowercase hexadecimal SHA-256 of the original document bytes. |
| Title, Correspondent, DocumentType, Tags, Amount | Library values as text. |
| DocumentDate, DueDate, ExpirationDate | Calendar dates in YYYY-MM-DD form when available. |
| Collections | An RDF Bag of names. The folder represents only one membership. |
| Favorite, NeedsReview | Lowercase `true` or `false`. |
| Summary, Entities | Optional summary and names, enabled together. |

Signed, encrypted, form and potentially protected PDFs default to the first row only. Even with details enabled the PDF stays unchanged. Sidecars are readable without the document password. Keep them private. A fingerprint links a packet to particular bytes. It cannot prove who wrote the text or validate a digital signature.

## Preservation and recovery

- The writer uses a separate XMP block for supported JPEG, PNG and simple PDF files. Existing XMP, complex PDFs, HEIC, read-only files, Finder tags and size limits can cause a sidecar instead. Automatic embedding requires the file with its packet and safety margin to fit below 64 MiB. The XML limit is 512 KiB.
- Only a recognized insertion that can be removed and reproduced byte for byte is treated as embedded metadata for deduplication. A matching sidecar must identify the exact content. An existing unrelated or unreadable companion can block filing. Resolve the conflict and retry.
- **Settings → Storage & Search → Recover Details from Files…** scans the selected folder and its subfolders without changing them. Download online-only items before checking. **Restore Missing** adds verified files absent from the library and keeps existing records. New imports get local identities. A minimal packet cannot restore omitted details.
- **Reconnect…** moves a separated sidecar alongside an exact match within the checked folder. It refuses to replace an existing companion. Finder changes are not monitored outside the intake folder.
- **Update File Details…** requires confirmation. It refreshes recognized, unchanged packets from the library using the current preferences. It skips conflicts, unknown fields and externally modified packets. It does not reorganize folders, create metadata for previously untagged files or convert between storage formats.
- With **Keep processed files in sync with edits** on, edits refresh matching files in the current processed folder. **Reprocess Library…** can also add new metadata to untagged documents. Existing embedded blocks require Automatic for refresh, and Database only leaves old metadata intact. Portable metadata does not include page text, history, filing rules or a full archive backup.
