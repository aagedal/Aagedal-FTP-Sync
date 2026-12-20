# Changelog

## 3.3.0 — 2026-12-20

- Add **Auto Edited JPEG metadata** options under **Processing → Auto Edited JPEG output** (applied exclusively to rendered Auto Edited JPEGs, leaving synced originals untouched):
  - Add one or multiple custom keywords (with chip editor, comma/semicolon entry, and structured keyword typeahead/picker) plus a separate opt-in **Add `aftp_edited` keyword** toggle.
  - Append optional text to IPTC and XMP descriptions with an automatic single space separating it from any existing description (and no leading space when the description is empty).
- Add round-trip **Download → Auto Edit → Upload to same FTP** workflow features:
  - Add **Add standard `_aftp_edited` suffix** and optional custom filename suffix controls for rendered Auto Edited JPEGs (placed after RAW+JPEG disambiguators and before `.jpg`, with double-append protection and filename safety checks).
  - Add **Ignore `_aftp_edited` files** and opt-in **Skip originals that already have an `_aftp_edited` copy** toggles under **File Filtering & Deletion**.
  - Add a separate opt-in **Add `aftp_sync` keyword** toggle under **Upload filenames & metadata** that appends `aftp_sync` to staged photo copies (or staged RAW XMP sidecars) without modifying local source files or triggering re-uploads.
  - Stamp rendered Auto Edited JPEGs with their render time as the file modification date while preserving original EXIF capture dates.
  - Extend automatic target deletion to clean up expired rendered Auto Edited JPEGs, honoring the longest retention rule across any jobs sharing the same Auto Edited folder (and pausing Auto Edited deletion if any sharing job keeps files indefinitely).
  - Add **chained event-driven job triggering** (**After new files, trigger job**) to immediately run a follow-up upload job whenever new files are transferred or rendered, with cycle prevention and coalesced follow-up passes.
  - Add an inline **loop-prevention guardrail** banner in Sync Job Settings when same-server download and upload jobs lack matching exclusions, with one-click quick fixes.

## 3.2.2 — 2026-12-19

- Improve **Auto Draft** face exposure prioritization and white balance accuracy (synced with Aagedal Photo Agent):
  - Track primary face frame coverage (`primaryFaceAreaFraction`) from Vision face bounding boxes and prioritize face exposure over bright background lights when a face covers a large portion of the frame or sits in a dark room with isolated background light fixtures, while keeping face highlight protection and melanin-rich white-wall protection strictly enforced.
  - Reduce white balance prior double-damping (`priorWeight` `0.08 → 0.015`) and widen the skin-tone magenta angle corridor (`-1.1 → -1.45 rad`) so cool/magenta-cast portraits recover natural skin tones cleanly.
  - Bump the Auto Draft processing dependency revision (`photo-agent-auto-draft-v3`) so stale reprocessing refreshes untouched Auto Drafts with the updated solver.

## 3.2.1 — 2026-12-19

- Fix selecting a custom **Auto Edited JPEG output** folder (and custom **Processed** folder) in Sync Job Settings: keep the folder picker target separate from SwiftUI's `isPresented` binding so dismissal no longer clears the target before the chosen folder and security-scoped bookmark are applied.
- Fix **Auto Edited** JPEG rendering and metadata fidelity:
  - Keep non-RAW export decoding in SDR to match analysis and prevent blown highlights on gain-map HDR HEIC/JPEG photos.
  - Fix the face-exposure highlight guard in `AutoDevelopDraftService` so highlight-clipping positive EV probes cannot win over highlight-safe candidates.
  - Wait for Metal upload completion before validating command-buffer status and integer-round downsampled export extents to prevent 1px edge fringes.
  - Mirror RAW XMP sidecar GPS coordinates and additional IPTC fields (`Credit`, `Source`, `Province/State`, `Country Code`) into rendered JPEGs, set EXIF/XMP `ColorSpace` to sRGB, and strip RAW TIFF IFD0 raster tags and stale XMP pixel dimensions.
  - Ignore non-photo companions (`.xmp`, `.wav`, `.mov`) when disambiguating rendered JPEG filenames and include known source/destination paths across sync ticks so RAW+JPEG pairs never overwrite each other.
  - Recognize crop-only Camera Raw edits (`crs:HasCrop="True"`) so Auto Draft preserves them.

## 3.2.0 — 2026-12-18

- Update the **Auto Draft** algorithm to match Aagedal Photo Agent:
  - Add face-guided vectorscope skin-tone `Tint` refinement to reduce green/magenta casts on portraits while leaving balanced skin untouched.
  - Expand `Blacks` (`±15`), add black-floor protection on face shadow lifts, and recover mid-tone `Contrast` after Highlights/Shadows adjustments.
  - Improve smaller high-confidence face detection on a 1,280 px Vision working image and fix `CIRAWFilter` `decoderVersion` initialization order for RAW analysis and rendering.
  - Standardize on the streamlined single Auto Draft engine (hiding the legacy Fast/Advanced picker while keeping saved jobs compatible).
- Port the **Aagedal Photo Agent Metal renderer** (`AutoDevelopEdit.metal` / `AutoDevelopImageRenderer`) to save rendered **Auto Edited** sRGB JPEG copies during sync and local reprocessing:
  - Choose per-job output mode: **XMP only**, **XMP + Rendered JPEG**, or **Rendered JPEG only** (leaving synced originals free of Camera Raw XMP edits).
  - Save rendered JPEGs either into a managed **`Auto Edited`** sub-folder inside the destination or into a separate **Custom Folder**, with configurable JPEG quality (`50–100%`, default `92%`) and optional max long-edge resolution limit (`Original`, `4096`, `3000`, `2048`, `1600`, or `1200` px).
  - Preserve EXIF, IPTC, and XMP metadata (including RAW sidecars), stamp `crs:AlreadyApplied="True"` and `xmp:CreatorTool`, disambiguate RAW+JPEG pairs (`<stem>_<EXT>.jpg`), and keep `"Auto Edited"` isolated from sync listings and previews.
- Move Auto Draft settings into a dedicated **Processing** tab in Sync Job Settings for easier discovery.

## 3.1.2 — 2026-12-18

- Fix manual **Reprocess** button reliability on active sync jobs:
  - Notify SwiftUI on every `SyncScheduler` busy-state transition so Reprocess and job
    actions never stay stuck disabled after a sync finishes, skips, or stops.
  - Queue manual reprocessing and preflight cleanly behind an in-flight sync tick instead
    of disabling the Reprocess and review-sheet Confirm buttons during background polls.
  - Clear `.preflighting` on every early exit so the preflight review sheet can no longer
    get stuck on `"Checking Files…"`.
  - Show the exact reason whenever Reprocess is disabled in Metadata Programming or Job
    Settings.
- Record a SHA-256 digest of the Auto Draft `crs:` output in XMP so reprocessing can
  safely re-draft untouched Auto Draft photos (for example after changing Fast ↔ Advanced
  or face detection) while preserving any manual edits made in Adobe Bridge, Camera Raw,
  or Aagedal Photo Agent.

## 3.1.1 — 2026-12-18

- Stamp `crs:AlreadyApplied="False"` and `crs:CompatibleVersion="234881024"` when writing
  Auto Draft Camera Raw adjustments so Adobe Bridge and Adobe Camera Raw recognize and
  badge the edits on both JPEGs and RAW XMP sidecars.
- Serialize `crs:Vibrance` when present in Auto Draft settings.

## 3.1.0 — 2026-12-18

- Add a per-job **Ignore sub-folders** option under File Filtering to sync only files
  directly inside the configured source folder and skip nested directories across local,
  FTP, and SFTP sources, including incremental listings, download/upload naming,
  reconciliation, and metadata preview.
- Add optional per-job **Auto Draft** Camera Raw editing during metadata processing,
  ported from Aagedal Photo Agent, with **Fast** and **Advanced** (dynamic tone curve)
  profiles that write non-destructive `crs:` XMP adjustments to JPEGs and RAW sidecars.
- Add a per-photographer opt-out for automatic draft editing, preserved across Shared
  Calendar refreshes, and automatically skip images that already have Camera Raw edits.
- Support Auto Draft settings in metadata preview, local reprocessing, and v3
  configuration export/import packages.

## 3.0.0 — 2026-10-26

- Add downloadable Norwegian and multilingual Whisper models in Settings → Voice Memos.
- Resolve `{voiceMemoTranscript}` from a matching WAV, using only its first 30 seconds.
- Add `{existingDescription}` with repeat-safe caption composition and the existing 2,000-byte caption limit.
- Retry images when their voice memo arrives later; report incomplete transcription in metadata details.

- Simplify navigation for new users. The menu-bar panel now has labeled **Sync Jobs**,
  **Metadata** and **Settings** buttons, with Start All, Stop All, About and Quit in
  one **…** menu. Each job row keeps sync, controls, folder and Start/Stop; its
  controls popover adds labeled Job Settings, Metadata and Open Folder shortcuts.
- Gather shared configuration in one Settings window. A new **General** tab holds
  Launch at Login, configuration import/export, the support bundle and an overview
  of each window. The separate Servers and Photographers windows are replaced by
  their Settings tabs, and **Sync Servers** is renamed **Shared Calendars**.
- Reprocess existing local files without contacting the source server. Source
  modification time comes from the time recorded at download, or from the file's own
  date when the job keeps source dates; camera capture time is read from the file.
  Files without a known source time are skipped and reported in the audit trail
  instead of blocking the whole batch. Voice memos are only transcribed again when the
  WAV is in the destination folder. Clarify the reprocessing summary wording.
- Edit Headline, Description and Copyright variables inline instead of in a separate
  Variables window. **Insert Variable** adds a variable at the cursor (macOS 15 and later;
  appended on macOS 14), with an example and any syntax error shown under the field.
  Variables always resolve, so the Resolve variables setting is gone; use {{ and }} for
  literal braces. Text saved without variables keeps its exact output when edited. Clips
  and photographers cannot be saved while a field's variables are invalid.
- Show Headline as a bordered input with a single label, like Description.
- Edit keywords as chips, matching Aagedal Photo Agent: press Return, or type or paste
  commas or semicolons, to add keywords; duplicates are skipped. Suggestions and a
  searchable structured keyword picker add a keyword with its parent keywords and
  synonyms. Keyword variables always resolve, as in the other fields.
- Read Photo Agent's structured keyword lists from its Lists folder, linked once in
  Settings → General. The bundled IPTC Media Topics list (CC BY 4.0) is available
  without a linked folder. FTP Sync never writes to the folder.
- Make the Settings window taller and resizable, keeping one size across tabs.
- Add an **Open Shared Calendars Settings…** link to a job's Metadata Sync tab, shown
  whether or not the job is attached to a calendar.
- Title the job editor window **Sync Jobs** and list Sync Jobs, Metadata Programming
  and Photographer Map in the Window menu (⌘1–⌘3), with About opening the app's own window.

- Publish processed RAW/XMP copies as one durable group before removing their
  sources. Preserve concurrent edits during rollback and retain recovery evidence
  after interrupted or conflicted processed-file handoff.

- Protect unsaved FTP server settings when switching servers, adding a server,
  changing Settings tabs or closing the window. New server drafts can be discarded.
- Keep stale server drafts from overwriting changes made in another window,
  including password changes. Offer password-loading retry and visible setup validation.
- Preserve custom server ports when loading saved connections in server settings
  and job setup. Apply protocol defaults only when the user changes the protocol.

- Keep open job settings in step with menu-bar Start/Stop and quick controls.
  Saving unrelated edits no longer restarts a paused job or restores old filters.
- Retry failed Keychain password loading without abandoning job edits; load both
  saved passwords together and preserve manually entered replacements.
- Add visible Set Up Location / Edit Location actions, show exact sync intervals,
  and hide the Saved confirmation when there are new unsaved edits.

- Retain a path manifest and output snapshots when ordinary local sync publication
  is interrupted. Block further sync until the partial group is reconciled, and
  preserve concurrent edits during collision-safe rollback.
- Refresh Sync Now after manual completion or failure so a rejected job can be
  retried without reopening its editor.

- Enable local face recognition with the user-approved Photo Agent matching defaults
  when a compatible People Library is selected and recognition is enabled for a job.
  Preserve conservative ambiguity checks and reject unavailable face quality.

- Remove the extra frame around job settings while retaining the three-section selector.

- Reopen committed libraries with valid SQLite write-ahead logs after interrupted
  runs. Validate a complete temporary snapshot without changing original files,
  while keeping damaged logs and unsupported database formats in recovery.

- Offer a confirmed Backup and Reset App Data action when startup cannot open a
  saved library, with a Finder shortcut to the backup and readable storage errors.
  Preserve existing data before resetting and block startup after an interrupted reset.

- Add a Docker server image and Compose deployment with persistent MariaDB, optional
  HTTPS, private setup credentials, health checks, and backup/restore helpers.
  Document Docker and manual PHP/SQL installation, upgrades, and recovery.

- Resolve conflicts in template-enabled shared calendars without rejecting active
  variables, while preserving independent edits and activation markers.

- Explain missing sync configuration and API files for both calendar protocols,
  and back off on HTTP rate limits and server outages while honoring Retry-After.

- Apply the same calendar document size limit when publishing and updating, and
  explain how to recover when a calendar exceeds that limit.

- Keep metadata reprocessing review open and up to date as asynchronous preflight
  completes, including recovery errors, file counts and available actions.

- Reduce local folder scan overhead while preserving symbolic-link checks at file
  access. Report inaccessible folders as errors and honor cancellation on empty scans.

- Preserve metadata outcome order when saved timestamps share a second, so a later
  failure cannot be replaced by an earlier success during reprocessing or history retention.

- Require recovery of retained reprocessing/reset folders before metadata preflight
  or another replacement, with a path-specific error and retry after recovery.

- Block Reset Job while retained reprocessing or reset recovery folders remain,
  preserving backups and download history in managed and ordinary destinations.

- Reject reprocessing batches whose RAW files share an XMP output before changing
  any files, including scheduled-only literal and variable templates.

- Reject metadata reprocessing receipts when the destination image or RAW sidecar
  changes during resolution, including passes that would not rewrite metadata.

- Limit clip reprocessing conflict review and audit results to the selected clip,
  and include its edited images in the scanned count.

- Retain audit receipts for completed files when a later input failure interrupts
  metadata reprocessing, while keeping the batch failure visible.

- Discard Metadata Programming reprocessing approval when its saved job, draft,
  filter or selected job changes; cancel pending preflight when leaving the editor.

- Review saved-file reprocessing before writing, with stale/incomplete and all-file
  filters, preflight counts, explicit approval for reviewed edited outputs, and
  completion status. Discard pending reviews when saved settings or drafts change.

- Include enabled face recognition and historical programming filename filters in
  saved-job geocoding previews. Show missing recognition prerequisites before
  preview/reprocessing, and allow admitted face-only jobs through reprocessing.
- Release temporary file buffers after each fingerprint chunk so large-image previews
  and reprocessing do not retain a full file's worth of hashing buffers. Check
  cancellation before opening fingerprint inputs and after the final read.
- Open routine version 3 installations directly: create a fresh store or migrate
  unambiguous current 2.9 data automatically, while retaining originals and
  stopping for backup-only, damaged or conflicting sources. Remove the permanent
  Startup and Recovery button from the ready menu panel; start paused calendar
  sync from Metadata Sync settings.
- Expose saved jobs, photographers and metadata clips to Codex, Claude Code and
  OpenCode through one local MCP server. Photographer and clip additions run in
  the admitted app session, reject unsaved drafts and invalid programming, and
  use the existing job/library save transaction.
- Let one-way server-to-local jobs derive camera filename prefixes from the photographers
  assigned on the current Metadata Programming day. Empty days select no files; previews
  use the selected day, while cleanup and reprocessing include historical assignments.
  Preserve existing fixed-initials jobs, and require configuration format 3 for exports
  containing the new filter choice.
- Expose each metadata timeline clip as one keyboard- and VoiceOver-accessible
  control with its assignment, time range, interaction guidance and edit action.
- Allow the version 3 startup lease to open its already-validated Application
  Support directory inside App Sandbox while retaining final-symlink and
  replacement checks. This fixes first-run preparation failing before migration.
- Add explicit AuraFace model status, download/install, cancellation, retry and
  removal controls to People Library settings. Model changes take effect after
  relaunch, and unconfigured builds keep recognition visibly disabled.
- Show per-file face-recognition outcomes and the final merged Person Shown proposal
  in read-only metadata preview, including preservation and optional Keywords behavior.
- Validate geocoding consent/settings and face-runtime prerequisites before reading a
  staged image, retaining the disabled literal no-read path while still resolving
  `{persons}` from existing Person Shown metadata when requested.
- Restore jobs configured to start on launch after a committed version 3 store passes
  startup admission, while keeping first migration, recovery, unavailable face jobs
  and calendar sync paused for explicit review.
- Admit an optional signed AuraFace runtime, immutable people library and calibrated
  policy before version 3 app writers are published. Use the same admitted context for
  transfer, reprocessing and read-only preview while keeping face-enabled jobs paused
  when any required dependency is unavailable.
- Back off automatic calendar-sync retries after connection failures, skip redundant requests to the same unavailable account, and retain immediate manual Retry Now. Refresh the calendar picker less often without slowing healthy linked-calendar updates.
- Avoid duplicate network-failure diagnostic entries and explain connection error codes without exposing addresses or credentials.
- Avoid rewriting the growing download-name map after every directory. Checkpoint it before source reads/removals and after the final listing, retaining the existing mapping format and restart guarantees.
- Read filename extensions without resolving the working directory for each scanned file, preserving existing filter behavior.

## 2.9.2 — 2026-09-09

- Sync saved metadata edits after a short pause in editing instead of waiting for the next polling cycle. Resume when drafts are saved or closed, and queue refresh requests made while another calendar operation is running.
- Distinguish saved changes waiting to sync from connection failures, retain the last successful sync time, and offer Retry Now when the server cannot be reached.
- Add regression coverage for rapid edits, open drafts, offline recovery, queued refreshes, and edits saved during an upload. Keep local processing preferences out of calendar sync requests.
- Show an explicit source modification time/download time choice for local downloads, retaining existing job preferences.
- Apply the job's modification-time choice to processed JPEG, RAW, and XMP copies as well as downloads.
- Track source signatures for download-time jobs so a newer local date does not hide subsequent same-name deliveries or sidecar updates. Existing copies without a receipt may be downloaded once to establish source history.
- Verify that folder watchers see finalized modification times for new files and replacements, and document Adobe Bridge sorting diagnostics.

## 2.9.1 — 2026-09-09

- Add an optional standardized `_aftpsync` upload suffix and a matching filename-filter toggle for shared-server workflows. Both default off and preserve existing job behavior.
- Add case-insensitive photographer-initial filters and filename prefix/suffix exclusions, including filtering ignored downloads before case-collision naming.
- Add optional prefixes and suffixes for one-way uploads, keeping local names, RAW/XMP companions, and repeat-run comparisons consistent. Use matching download exclusions when returning edited files to the same server.
- Detect source XMP companion updates in one-way photo/RAW jobs even when the RAW itself is unchanged; retain source receipts when automatic metadata rewrites XMP to prevent repeated transfers.
- Extend FTP, FTPS, and SFTP integration coverage with a shared-server download/upload cycle and rejected-upload size verification.

- Defer source files whose size changes during download until the next sync obtains a fresh listing, while continuing other transfers and showing a waiting warning. Keep strict size limits, existing destination copies, and RAW/XMP groups intact.

- Add an optional per-job setting to overwrite repeated downloads whose names differ only by capitalization, selecting the newest server variant and retaining one local filename. Existing jobs continue to preserve both copies.
- Automatically give case-colliding files distinct, remembered local names during one-way FTP/FTPS/SFTP downloads. Preserve both files and original server names, including across retries and restarts. Ambiguous RAW/XMP companions and colliding directories retain their safety checks.

## 2.9.0 — 2026-09-09

- Share metadata calendars or selected dates through a user-configured HTTPS PHP/MySQL server, with editor/read-only invitations, automatic polling, offline edits and explicit conflict resolution.
- Open calendar sharing from Metadata Timeline. Receive into a chosen local job, with an option to duplicate populated jobs while preserving the original programming and disabling automatic running and launch startup on both jobs.
- Simplify calendar setup with a single Activate Sync action for new or existing shared calendars, support for pasting a complete invitation, and a clear note about the approximately ten-second sync interval. After receiving, select the linked job in the Metadata window.
- Show per-job calendar sync status, fetching/sending activity, last successful sync, manual retry and saved diagnostic history directly from the Metadata window.
- Save pending metadata clip deletions before switching jobs. Deleting the last clip disables automatic metadata processing so the empty calendar can be saved; failed saves retain the current draft, and undo restores the prior processing setting.
- Merge independent clip and field edits automatically. Resolve competing edits or deletion-versus-edit conflicts per clip while keeping unrelated changes; review overlapping schedules together and reject stale resolutions if the calendar changes again.
- Preserve local programming and pause sync if a calendar's shared date range or time zone changes, or the server returns an older revision after a backup restore.
- Allow manual `.aftpsync` imports containing overlapping metadata clips, keeping the clips and showing a warning. Live calendar sync and normal schedule validation retain their overlap checks.
- Run the disposable PHP/MySQL calendar integration suite in release CI.

## 2.8.1 — 2026-09-08

- Reject duplicate server listings without crashing, wait for cancelled listings before closing their sessions, and prevent SFTP root validation from restoring stale connection state.
- Preserve reset recovery files when rollback fails, and redact passwords from malformed FTP replies in error history.

- Clear clip highlighting when keyboard playhead navigation lands in empty timeline space; select only the clip containing the playhead.

- Make Photographer Map marker dragging follow the pointer directly, with a fixed pin-center anchor and map navigation suspended during a marker move.

- Merge imported metadata programming by clip UUID: update matching clips, add new clips, and retain local clips omitted from an export. Incoming versions win; overlapping assignments are rejected before saving.
- Preserve full clip durations and stable identities in selected-day exports, including overnight assignments.

- Verify staged source contents against the original download before processed-file removal, restoring changed files and their companions instead of deleting them.
- Retain recovery backups and report their locations when destination rollback fails.
- Reject overlapping source and destination folders for ordinary local sync jobs to prevent recursive copying.

## 2.8.0 — 2026-09-04

### Safer unattended operation

- Pause automatic jobs whose FTP, FTPS, or SFTP profile was recovered from backup until its connection settings have been reviewed.
- Bound SFTP file operations with inactivity deadlines and promptly close stalled or cancelled channels while retaining actionable timeout history.
- Reset ordinary download destinations using a durable ownership manifest, preserving unrelated files and recoverable state when deletion fails.
- Move source-signature history into an indexed, recoverable SQLite database with conservative retention and pruning.

### Improved Photographer Map

- Make photographer tracks specific to each programming day and automatically carry a track forward when a clip extends past midnight.
- Move metadata clips directly between photographer tracks by dragging them vertically.
- Replace the Photographer Map time slider with a responsive, compact per-photographer schedule overview that distinguishes clips with and without locations, supports direct selection, and opens clips in Metadata Programming on double-click.
- Fit the map to every clip location for the selected day.

### Accessibility and release confidence

- Improve VoiceOver and keyboard access with explicit descriptions for image-only actions, arrow-key Photographer Map timeline scrubbing, and an English localization catalog.
- Keep timelines, menu-bar controls, configuration sheets, and status messages legible and operable at accessibility text sizes without relying on color alone.
- Target Apple silicon Macs with an arm64-only application build.
- Add release-identity validation, scheduled FTP/FTPS/SFTP integration tests, and signed UI smoke coverage on a trusted runner.

## 2.7.1 — 2026-09-03

- Remove the duplicate photographer name shown beneath each marker in the Photographer Map.

## 2.7.0 – 2026-09-03
### Faster, more dependable syncing
- Eligible new files can begin transferring before a large remote folder has finished scanning.
- Optional content verification detects changed files even when their size and modification date are identical.
- Completed transfers remain visible if a later part of the sync fails.
- Safer publishing and rollback prevent partially copied files or RAW/XMP pairs from being left behind.
- Shared limits keep simultaneous jobs from overwhelming the same server.

### Reusable server profiles
- Save FTP, FTPS, and SFTP connections as named server profiles.
- Reuse one server across multiple jobs while giving each job its own remote folder.
- See which jobs use a server before editing or deleting it.
- Duplicate a profile when you need separate credentials or trust settings.
- Existing remote connections are migrated automatically while preserving Keychain credentials.

### Improved metadata programming
- Add an optional GPS location to timeline clips and write it to image metadata or RAW XMP sidecars.
- View photographers’ scheduled positions in the new Photographer Map, with date selection and a time scrubber.
- Copy and paste a day’s programming, or Option-drag clips to duplicate them.
- Export programming for a specific day and import programming directly into a selected job.
- Reprocess matching files for an entire job, one photographer, or a single timeline clip.
- Photographer settings now autosave and provide clearer validation.
- Improved timeline layout, keyboard accessibility, navigation, and window focus behavior.

### Safer configuration transfer
- Export sync jobs, metadata programming, or both in a single .aftpsync package.
- Packages are password-protected by default.
- Keychain passwords and machine-specific folder permissions are never exported.
- Imported jobs receive new identities and start disabled, allowing folders and passwords to be reviewed before syncing.

### Clearer failure reporting
- The menu-bar icon now distinguishes failures and warnings.
- Throttled macOS notifications highlight failures that need attention.
- Sync failure history preserves useful partial-progress information.
- Export a privacy-safe support bundle containing recent diagnostics without filenames, paths, server details, credentials, or raw error messages.

### Additional improvements
- RAW files and their XMP companions are treated as one recoverable group during cleanup.
- Unsaved job changes are protected when switching jobs or closing the window.
- New jobs remain drafts until successfully saved.
- Photographer-sorted output folders use readable names such as Photographer Name (INITIALS), with safe disambiguation when names collide.
- Refined menu-bar controls and quicker access to common job actions.
- Expanded automated coverage for FTP, FTPS, SFTP, security checks, configuration transfer, and core user workflows.


## 2.6.0 — 2026-08-30

- Add Custom Folder and Processed sub-folder modes for processed-file handoff.
- Add a managed main-folder layout with isolated `Synced Files` and `Processed Files` sibling roots.
- Optionally sort processed pictures into safe per-photographer sub-folders while retaining source-relative paths and RAW sidecars.
- Patch the transitive SwiftNIO SSH memory-corruption vulnerability CVE-2026-43798 and add its upstream regression coverage.
- Upgrade Swift Crypto to 4.5.1 to address CVE-2026-43823.
- Require explicit verification and approval of SFTP `SHA256:` host-key fingerprints before a job can be saved or credentials accepted.
- Bound FTP/FTPS reply lines, multiline replies, and directory listings, with inactivity timeouts for network reads and writes.
- Add a documented vendored-dependency baseline and a regression guard script.

## 2.5.0

- Start the 2.5 metadata workflow with per-job photographer profiles, filename-prefix matching, scheduled day clips, and SwiftExif-powered IPTC/XMP writing for files synced to local folders.
- Add a dedicated metadata-programming window with a calendar, photographer library, visual day tracks, cross-day confirmation, and clip copying between photographers.
- Replace the compact system calendar with a full-width month grid that highlights programmed days and keeps month and today navigation close at hand.
- Keep photographer profiles in a backup-protected library shared across sessions and sync jobs, with quick reuse from the metadata programmer.
- Support comma-separated filename initials so one photographer can use multiple cameras with different filename prefixes.
- Add per-job photographer reordering, default and date-specific work-hour backgrounds with week-level editing, and a Settings window for managing shared photographer profiles.
- Leave unscheduled timeline periods empty instead of rendering orange gap overlays.
- Add direct timeline editing with configurable snapping, edge resizing, multi-clip copy/paste, schedule warnings, continuation markers, and keyboard navigation.
- Write programmed metadata to XMP sidecars for RAW photos, including DNG and CR3, while preserving the original camera files byte-for-byte.
- Add a reusable, backup-protected metadata preset library shared across jobs and days while keeping timeline clips as standalone snapshots.
- Add confirmed, on-demand reprocessing for matching files already in a local destination, preserving modification dates and generating RAW sidecars without rewriting camera files.
- Report metadata applied, skipped, and failed separately and retain a bounded, backup-protected per-file audit trail with photographer, clip, timestamp policy, diagnostic detail, and SwiftExif warnings.
- Add a read-only local-folder preview that evaluates an unsaved programming draft before automatic metadata is enabled.
- Make metadata preview and reprocessing idempotent by recognizing already-applied IPTC/XMP values and preserving existing non-empty fields without rewriting files.
- Add an opt-in local processed folder per job that receives successfully tagged files and RAW sidecars before originals are removed from local or remote sources.
- Persist original source signatures so equal-timestamp source changes remain detectable after embedded metadata changes destination size.
- Fall back to the untouched downloaded file when metadata writing fails, while recording the failure and preserving atomic destination replacement.
- Add JPEG, TIFF, DNG, CR3, HEIC, and XMP-sidecar round-trip and recovery coverage.
- Stage FTP, FTPS, and SFTP uploads under private names, verify their sizes when requested, and publish them by rename with rollback protection.
- Reject local destination paths that traverse symbolic links or collide by case or Unicode normalization.
- Keep automatic-sync failures visible and use exponential retry backoff up to five minutes.
- Report ambiguous two-way conflicts instead of silently presenting them as an empty successful run.
- Only show a successful save or start Sync Now after the job file has been committed.
- Back up valid job files and recover damaged primary files with recovered jobs paused for review.
- Remove orphaned Keychain credentials when an endpoint no longer uses them.

## 2.0.0 — 2026-08-21

- Rebuilt the application as a native SwiftUI menu-bar utility.
- Added configurable FTP, FTPS, SFTP, and local endpoints.
- Added multiple concurrent sync jobs and per-job schedules.
- Added upload, download, two-way, and local-to-local synchronization.
- Added JPEG, RAW, photo, video, all-file, and custom extension filters.
- Added recent-file filtering for fast newsroom workflows.
- Added a per-job option to show the latest sync session's transfer count instead of the cumulative count.
- Added Keychain credentials and durable security-scoped folder bookmarks.
- Fixed local folder selection so sandbox permission bookmarks are captured and shown reliably.
- Added optional age-based cleanup for matching files in a one-way job's local target.
- Added validation that cleanup is older than the source sync window and can never run against a source, remote target, two-way job, or overlapping local folder.
- Added atomic local writes, metadata preservation, path validation, TLS validation, and SSH host-key pinning.
- Removed the bundled rclone executable.
- Added unit and local integration tests.
