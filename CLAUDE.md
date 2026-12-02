# Google Drive & Docs Dok Service

This repository contains a Dok Service that exposes Google Drive, Google Docs and Google Sheets operations through the Dok MCP proxy.

## Rules

- Keep the configured `root_folder_id` as the hard security boundary.
- Validate every resource ID before reading or writing.
- Never add sharing, permission, ownership, or public-link operations to the agent tools.
- Never log OAuth access tokens or refresh tokens.
- Use Google Drive API for file and folder operations.
- Use Google Docs API `batchUpdate` for document content changes.
- Require a revision ID for agent edits whenever one was returned by a preceding read.
- Every result that carries `revision_id` also carries `revision_token` (`GoogleWorkspace.revision_token`). Every `required_revision_id` parameter must accept both via `GoogleWorkspace.revision_matches?`; the token is resolved to the full ID before it is sent to Docs `writeControl`.
- Keep API responses bounded; do not return unbounded Drive listings or exports.
- Agents must never compute Google Docs indices. Use `google_append_table_row` to add rows and `google_update_table_cell` to fill existing cells; both compute all structural indices server-side.
- `google_update_table_cell` must never insert rows, overwrite meaningful content without `replace_existing`, or write when selectors are ambiguous or the revision is stale. Every write is verified by re-reading the document.
- Never return Docs indices from `google_inspect_document_tables`; agents address cells with semantic selectors or `cell_id`.
- Always use `includeTabsContent: true` and `tabId` for structural Docs operations. Never use `endOfSegmentLocation` for table content.
- Agents address spreadsheet cells with tab names and A1 notation only. Never expose or accept sheet IDs or grid indices; `SheetRanges` computes them.
- Sheets has no `writeControl`: the Drive file `version` is the spreadsheet `revision_id`. Every Sheets write except `google_append_rows` requires `required_revision_id`.
- Sheets value writes use `USER_ENTERED`, never overwrite different content without `replace_existing`, and are verified by reading the range back.
- Sheets `batchUpdate` calls are sent once without retries.
- Never allow formulas that read other files or the internet (`SheetRanges::BLOCKED_FUNCTIONS`: IMPORTRANGE, IMPORTDATA, IMPORTXML, IMPORTHTML, IMPORTFEED, IMAGE); they would bypass the folder boundary or leak data.
- Deduplication is configurable per call (`dedup.match`: `date`, `exact`, or `none`). The tool writes cell values verbatim; normalisation only applies to the dedup comparison.

## Architecture

- `lib/google_workspace.rb` — Google Drive and Docs API client with scope enforcement.
- `lib/doc_tables.rb` — Pure helpers for structural table operations (parsing, matching, dedup, verification). No network calls.
- `lib/doc_table_cells.rb` — Pure helpers for cell-targeted edits (selector resolution, cell state, inspection, post-write verification). No network calls.
- `lib/google_sheets.rb` — Google Sheets operations (`GoogleWorkspace::Sheets`, included in `Client`).
- `lib/sheet_ranges.rb` — Pure helpers for Sheets: A1 parsing, grid ranges, colours, number formats, request builders, value comparison. No network calls.
- `spec/support/fake_docs_model.rb` — In-memory Docs model that applies `deleteContentRange`/`insertText` with UTF-16 indices; use it for write-path specs.
- `spec/support/fake_sheets_model.rb` — In-memory Sheets model (values, dimensions, tabs, sort) plus a Drive stand-in that reports its version; use it for Sheets write-path specs.
- `lib/tools/` — Thin tool handlers that delegate to the client.
- `app.rb` — Sinatra endpoint that dispatches tool calls.
- `manifest.json` — MCP tool definitions and OAuth/configuration schema.

## Verification

```bash
bundle exec rspec
```
