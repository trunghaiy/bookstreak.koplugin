# Changelog



## 1.0.7 (2027-01-02)

- Sync now tells you which books weren't saved in full, and why.
- Reading waiting to be sent is kept if your e-reader loses power, and a sync that fails partway no longer loses the books after it.
- Notes you add later to a highlight now arrive, including ones written offline.
- Large libraries are sent in smaller parts, so a long list of books gets through.
- Your book's language is sent along, so BookStreak finds the right edition.


## 1.0.6 (2026-12-27)

- Your progress stays right after you change the font size or layout. Before, a book could show the wrong progress or be marked finished too early.


## 1.0.5 (2026-12-26)

- Sync now tells you how many books it skipped because you removed them from your BookStreak library, instead of saying "Already up to date". Add them back in the app to sync them again.


## 1.0.4 (2026-10-08)

- sync standalone notes (not attached to highlights) as separate entries
- fix history map crash when sidecar file is missing or malformed
- fix series_position not syncing for books in a series
- update skipped-annotations message to mention notes support
- remove misleading "try a full sync" from error messages
- add support email to sync error messages for easier troubleshooting


## 1.0.3 (2026-10-08)

- fix Invalid Date in journal + surface annotation sync gaps
- fix 8 wrong column refs in process_koreader_book RPC

## 1.0.2 (2026-09-06)

- fix false "Finished" status on reflowable eBooks — use static book.pages instead of reflow-variable psd.total_pages for page count

## 1.0.1 (2026-08-28)

- clean series names at plugin source before sync
- Correct changelog for koreader plugin

## 1.0.0 (2026-08-02)

### Performance
- Build history map once per sync instead of scanning history.lua per book — O(1) lookups for annotations and ISBN extraction, significantly faster for large libraries

### Improvements
- Raise auto-sync page threshold from 10 to 25 turns to reduce session fragmentation (fewer duplicate sessions from incremental syncs during long reading sittings)
- Support CREngine string-format identifiers for ISBN extraction (e.g. `isbn:978...` in newline-separated strings)

### Refactoring
- Extract `_buildHistoryMap()` for shared md5→file_path resolution across annotations and ISBN lookup
- Extract `_extractIsbnFromProps()` for cleaner, testable ISBN parsing from doc_props

## 0.2.0 (2026-07-26)

- merge "Sync now" and "Sync status" into one menu item showing last sync time
- auto-sync reading progress every 10 page turns with 30-second debounce
- promote BookStreak Sync to tools menu (no longer buried in "More tools")
- fix dead onOpenDocument handler (renamed to onReaderReady)
- sync current book on device suspend
- track sync failures for display in menu label

## 0.1.3 (2026-07-23)

- strip markdown link syntax from update dialog release notes
- integrate updater into main menu with auto-check on launch
- implement full self-updater module with download, validate, swap
- add version/update_url to _meta.lua, dynamic version in api.lua
- add version comparison and tag parsing with tests
- three sync correctness fixes from beta triage
- auto-paginate sync for 50+ book libraries

## 0.1.0 (2026-07-16)

- Initial release
- Sync reading sessions on book close
- Sync highlights and notes from sidecar files
- Offline queue with automatic retry on WiFi reconnect
- Settings UI for credentials and sync preferences
