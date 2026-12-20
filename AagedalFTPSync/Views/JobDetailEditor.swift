import SwiftUI
import UniformTypeIdentifiers

struct JobDetailEditor: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @ObservedObject var session: JobEditingSession
    let onDiscardNewJob: () -> Void
    @State private var showDeleteConfirmation = false
    @State private var showResetConfirmation = false
    @State private var resetReview: JobResetReview?
    @State private var isPreparingReset = false
    @State private var saveConfirmation = false
    @State private var showMetadataAudit = false
    @State private var showSyncFailureHistory = false
    @State private var folderPicker = JobFolderPickerState()
    @State private var folderPickerError: JobFolderPickerState.PickerError?
    @State private var showCredentialLoadError = false
    @State private var selectedSettingsTab: SettingsTab = .serverAndSync

    private enum SettingsTab: Hashable {
        case serverAndSync, metadata, metadataSync, processing, files
    }

    private var draft: SyncJob {
        get { session.draft }
        nonmutating set { session.draft = newValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Job settings", selection: $selectedSettingsTab) {
                Text("Server & Sync").tag(SettingsTab.serverAndSync)
                Text("Metadata").tag(SettingsTab.metadata)
                Text("Metadata Sync").tag(SettingsTab.metadataSync)
                Text("Processing").tag(SettingsTab.processing)
                Text("File Filtering & Deletion").tag(SettingsTab.files)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            let loopWarnings = currentLoopPreventionWarnings
            if !loopWarnings.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(loopWarnings) { warning in
                        HStack(alignment: .center, spacing: 10) {
                            Label(warning.message, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .labelStyle(AccessibleStatusLabelStyle(symbolColor: .orange))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            if let quickFix = warning.quickFix {
                                Button(quickFixTitle(for: quickFix)) {
                                    applyLoopQuickFix(quickFix)
                                }
                                .controlSize(.small)
                                .accessibilityIdentifier("loop-prevention-quick-fix")
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.10))
                .accessibilityIdentifier("loop-prevention-banner")
                Divider()
            }

            Group {
                switch selectedSettingsTab {
                case .serverAndSync: serverAndSyncSettings
                case .metadata: metadataSettings
                case .metadataSync:
                    if session.isNewJob {
                        VStack(spacing: 16) {
                            Text("Save this job before attaching a metadata sync server.")
                            Button("Save Job") { save() }
                                .disabled(draft.validationMessage != nil || session.credentialLoadError != nil)
                            Button("Open Shared Calendars Settings…") {
                                store.settingsTab = .metadataSync
                                store.metadataSyncSettingsTab = .calendars
                                RegularWindowController.shared.prepareForOpening()
                                openSettings()
                            }
                            .buttonStyle(.link)
                            .accessibilityIdentifier("open-shared-calendars-settings")
                        }
                    } else {
                        MetadataCalendarSettingsView(fixedJobID: draft.id, beforeAttachment: { save() })
                            .id(draft.id)
                    }
                case .processing: processingSettings
                case .files: fileSettings
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            HStack {
                Button(session.isNewJob ? "Discard Draft" : "Delete Job", role: .destructive) {
                    showDeleteConfirmation = true
                }
                    .disabled(store.isJobBusy(draft.id))
                    .help(store.isJobBusy(draft.id) ? "Wait for the current job operation to finish." : "Delete this job.")
                Button("Reset Job…", role: .destructive) {
                    Task {
                        isPreparingReset = true
                        defer { isPreparingReset = false }
                        let review = await store.resetPreview(for: draft.id)
                        guard let review, draft == review.job else { return }
                        resetReview = review
                        showResetConfirmation = true
                    }
                }
                    .disabled(resetUnavailableReason != nil)
                    .help(resetUnavailableReason ?? "Delete downloaded files and clear this job's download history.")
                Spacer()
                if let validationMessage = draft.validationMessage {
                    Label(validationMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .labelStyle(AccessibleStatusLabelStyle(symbolColor: .orange))
                        .lineLimit(3)
                } else if saveConfirmation && !session.hasUnsavedChanges {
                    Label("Saved", systemImage: "checkmark.circle.fill")
                        .labelStyle(AccessibleStatusLabelStyle(symbolColor: .green))
                }
                Button("Sync Now") {
                    if save() { store.runNow(draft.id) }
                }
                .disabled(draft.validationMessage != nil || session.credentialLoadError != nil || store.isJobBusy(draft.id))
                Button("Save") { save() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(draft.validationMessage != nil || session.credentialLoadError != nil)
                    .accessibilityIdentifier("save-job")
            }
            .padding(14)
        }
        .navigationTitle(draft.name)
        .onChange(of: draft) { _, _ in invalidateChangedResetReview() }
        .onChange(of: store.jobs) { _, _ in invalidateChangedResetReview() }
        .onChange(of: store.metadataSyncSettingsJobID) { _, _ in openRequestedMetadataSyncSettings() }
        .onChange(of: session.jobID) { _, _ in openRequestedMetadataSyncSettings() }
        .onAppear {
            openRequestedMetadataSyncSettings()
            session.loadCredentials(using: store)
            if session.credentialLoadError != nil {
                showCredentialLoadError = true
            }
        }
        .fileImporter(
            isPresented: $folderPicker.isPresented,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false,
            onCompletion: { result in
                if let error = folderPicker.apply(result, to: &session.draft) {
                    folderPickerError = error
                }
            },
            onCancellation: {
                folderPicker.cancel()
            }
        )
        .alert(folderPickerError?.title ?? "Folder", isPresented: Binding(
            get: { folderPickerError != nil },
            set: { if !$0 { folderPickerError = nil } }
        )) {
            Button("OK") { folderPickerError = nil }
        } message: {
            Text(folderPickerError?.message ?? "")
        }
        .alert("Saved Passwords", isPresented: $showCredentialLoadError) {
            Button("Retry") { session.loadCredentials(using: store) }
            Button("OK") {}
        } message: {
            Text(session.credentialLoadError ?? "")
        }
        .confirmationDialog(
            session.isNewJob ? "Discard “\(draft.name)”?" : "Delete “\(draft.name)”?",
            isPresented: $showDeleteConfirmation
        ) {
            Button(session.isNewJob ? "Discard Draft" : "Delete Job", role: .destructive) {
                if session.isNewJob {
                    session.markDiscarded()
                    onDiscardNewJob()
                } else {
                    store.removeJob(draft.id)
                }
            }
        } message: {
            Text(session.isNewJob
                ? "This job has not been saved, so no stored jobs or credentials will be changed."
                : "Files are not deleted, but this job and its saved credentials will be removed.")
        }
        .confirmationDialog("Reset “\(resetReview?.job.name ?? draft.name)”?", isPresented: $showResetConfirmation) {
            Button("Delete Downloads and Reset", role: .destructive) {
                guard let review = resetReview, draft == review.job else { return }
                if store.resetJob(review) {
                    draft.isEnabled = false
                    draft.startsOnAppLaunch = false
                }
                resetReview = nil
            }
            .disabled(resetReview == nil)
        } message: {
            Text(resetConfirmationMessage)
        }
    }

    private func openRequestedMetadataSyncSettings() {
        guard store.metadataSyncSettingsJobID == draft.id else { return }
        selectedSettingsTab = .metadataSync
        store.metadataSyncSettingsJobID = nil
    }

    private var serverAndSyncSettings: some View {
        Form {
            Section("Job") {
                TextField("Name", text: $session.draft.name)
                    .accessibilityIdentifier("job-name")
                Toggle("Two-way sync", isOn: twoWayBinding)
            }

            if let message = session.credentialLoadError {
                Section("Saved passwords need attention") {
                    Text(message).font(.callout)
                    Button("Retry Loading Passwords") { session.loadCredentials(using: store) }
                }
            }

            Section("Automatic syncing") {
                Toggle("Automatic syncing enabled", isOn: $session.draft.isEnabled)
                    .help("Repeatedly sync this job while the app is open.")
                    .accessibilityIdentifier("automatic-sync-enabled")
                LabeledContent("Check every") {
                    HStack {
                        Slider(value: intervalSecondsBinding, in: 5...300)
                            .frame(width: 220)
                        Text(intervalLabel).monospacedDigit().frame(width: 72, alignment: .trailing)
                    }
                }
                .disabled(!session.draft.isEnabled)
                .help("Wait this long after a sync finishes before checking again.")
                Toggle("Enable automatically on app launch", isOn: startOnAppLaunchBinding)
                    .help("Enable automatic syncing for this job each time the app opens.")

                if !triggerableJobs.isEmpty || draft.triggeredJobID != nil {
                    Picker("After new files, trigger job", selection: triggeredJobBinding) {
                        Text("None").tag(UUID?.none)
                        ForEach(triggerableJobs) { candidate in
                            Text(candidate.name).tag(Optional(candidate.id))
                        }
                    }
                    .accessibilityIdentifier("triggered-job-picker")
                    Text("Immediately runs the selected job whenever this job transfers or renders new files, even if the triggered job's own timer is off.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Display") {
                Toggle("Show latest sync session count only", isOn: latestSessionTransferCountBinding)
                    .help("A sync session is one scheduled check or a manual Sync Now run.")
            }

            if shouldShowSyncStatus {
                syncStatusSection
            }

            Section("Locations") {
                HStack(alignment: .top, spacing: 12) {
                    EndpointSummaryCard(
                        title: draft.direction == .bidirectional ? "Location A" : "Source",
                        endpoint: firstEndpointBinding,
                        password: firstPasswordBinding,
                        serverProfiles: store.serverProfiles
                    )

                    directionControl

                    EndpointSummaryCard(
                        title: destinationLocationTitle,
                        endpoint: secondEndpointBinding,
                        password: secondPasswordBinding,
                        serverProfiles: store.serverProfiles
                    )
                }
                .padding(.vertical, 4)
            }

            Section("Safety") {
                if draft.supportsCaseVariantDownloads {
                    Toggle("Overwrite repeated filenames with different capitalization", isOn: Binding(
                        get: { session.draft.overwritesCaseVariantDownloads },
                        set: { session.draft.overwritesCaseVariantDownloads = $0 }
                    ))
                    Text("Uses the newest server file for names such as PHOTO.JPG and PHOTO.jpg, keeping one local filename. Equal timestamps use a consistent filename order. When off, both files are kept. Existing renamed copies are not removed. RAW/XMP companion conflicts still require manual renaming.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                if hasLocalOneWayTarget {
                    Picker("File modification time", selection: $session.draft.preserveModificationDates) {
                        Text("Source modification time").tag(true)
                        Text("Download time").tag(false)
                    }
                    Text("Download time uses the time each file is saved locally, including processed copies, so date-modified sorting follows arrivals. Existing files without saved source history may be downloaded once.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Toggle("Preserve modification dates", isOn: $session.draft.preserveModificationDates)
                }
                Toggle("Verify file sizes", isOn: $session.draft.verifyFileSizes)
                Toggle(
                    "Compare contents when size and date match",
                    isOn: matchingContentVerificationBinding
                )
                .help("Downloads matching files and compares SHA-256 checksums. This is slower, especially for remote folders.")

                Text("Transfers are written to a temporary file first. Two-way sync keeps the newest copy and never deletes files.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var metadataSettings: some View {
        Form {
            Section("Metadata") {
                LabeledContent("Automatic metadata") {
                    Label(
                        metadataStatus,
                        systemImage: currentMetadataAutomation?.isEnabled == true
                            ? "checkmark.circle.fill"
                            : "pause.circle"
                    )
                    .labelStyle(AccessibleStatusLabelStyle(
                        symbolColor: currentMetadataAutomation?.isEnabled == true ? .green : .secondary
                    ))
                }
                Button("Open Metadata Programming…") {
                    store.selectedJobID = draft.id
                    RegularWindowController.shared.prepareForOpening(windowID: "metadata-programming")
                    openWindow(id: "metadata-programming")
                }
                .accessibilityIdentifier("open-metadata-programming")
                .disabled(session.isNewJob)
                .help(session.isNewJob ? "Save this job before programming metadata." : "Open metadata programming for this job.")
                if session.isNewJob {
                    Text("Save this job first, then open Metadata Programming to add photographers and their schedules. You can choose processed-folder and sorting preferences now.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text("Assign permanent photographer profiles to filename initials, then program Headline, Description, and Keywords on a day timeline.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                MetadataProcessingTimeZonePicker(
                    selectedIdentifier: draft.metadataProcessingTimeZoneIdentifier,
                    savedIdentifier: savedJob?.metadataProcessingTimeZoneIdentifier,
                    hasActivatedTemplates: currentMetadataAutomation?.hasActivatedTemplates == true || draft.metadataGeocoding?.isEnabled == true,
                    onSelect: session.selectMetadataProcessingTimeZone
                )

                DisclosureGroup("Metadata audit trail", isExpanded: $showMetadataAudit) {
                    MetadataAuditTrailView(entries: store.metadataAuditTrail(for: draft.id))
                        .frame(minHeight: 220, idealHeight: 300)
                        .padding(.top, 6)
                }
            }

            Section("Saved metadata processing") {
                SavedMetadataProcessingActionsView(store: store, savedJob: savedJob,
                    hasUnsavedChanges: session.hasUnsavedChanges)
            }

            Section("Geocoding") {
                MetadataGeocodingSettingsView(settings: $session.draft.metadataGeocoding,
                    savedJob: savedJob)
            }

            Section("Face recognition") {
                Toggle("Recognize people locally", isOn: faceRecognitionEnabledBinding)
                    .accessibilityIdentifier("face-recognition-enabled")

                Toggle("Add recognized names to Keywords", isOn: faceRecognitionKeywordsBinding)
                    .disabled(draft.metadataFaceRecognition == nil)
                    .accessibilityIdentifier("face-recognition-keywords")

                Text("Accepted names are appended to existing Person Shown values. When available, recognition runs locally and never enrolls new reference faces.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let blocker = store.metadataFaceRecognitionRuntimeBlocker(for: draft) {
                    Label(blocker, systemImage: "exclamationmark.triangle.fill")
                        .labelStyle(AccessibleStatusLabelStyle(symbolColor: .orange))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("face-recognition-status")
                        .accessibilityLabel("Face recognition status")
                        .accessibilityValue(blocker)
                } else if draft.metadataFaceRecognition != nil {
                    Label("Face recognition is ready.", systemImage: "checkmark.circle.fill")
                        .labelStyle(AccessibleStatusLabelStyle(symbolColor: .green))
                        .accessibilityIdentifier("face-recognition-status")
                        .accessibilityLabel("Face recognition status")
                        .accessibilityValue("Ready")
                } else {
                    Label("Face recognition is off.", systemImage: "pause.circle")
                        .labelStyle(AccessibleStatusLabelStyle(symbolColor: .secondary))
                        .accessibilityIdentifier("face-recognition-status")
                        .accessibilityLabel("Face recognition status")
                        .accessibilityValue("Off")
                }

                if let schedulingBlocker = store.metadataFaceRecognitionSchedulingBlocker(for: draft) {
                    Text(schedulingBlocker)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("face-recognition-scheduling-status")
                }

                Button("Manage People Library…") {
                    store.settingsTab = .peopleLibrary
                    RegularWindowController.shared.prepareForOpening()
                    openSettings()
                }
                .disabled(store.peopleLibraryController == nil)
                .help(store.peopleLibraryController == nil
                    ? "People Library becomes available after version 3 storage is admitted."
                    : "Open People Library settings.")
                .accessibilityIdentifier("open-people-library-settings")
            }

            Section("After metadata") {
                Toggle(
                    "Move successfully tagged source files to a processed folder",
                    isOn: processedFolderEnabledBinding
                )

                if draft.movesProcessedFiles {
                    Picker("Processed files location", selection: processedFilesLocationBinding) {
                        ForEach(ProcessedFilesLocation.allCases) { location in
                            Text(location.title).tag(location)
                        }
                    }
                    .pickerStyle(.segmented)

                    switch draft.effectiveProcessedFilesLocation {
                    case .customFolder:
                        LabeledContent("Processed folder") {
                            HStack {
                                Text(customProcessedFolderPath)
                                    .foregroundStyle(draft.processedFolder?.localPath.isEmpty == false ? .primary : .secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Button("Choose…") { folderPicker.present(.processedFolder) }
                            }
                        }
                    case .processedSubfolder:
                        LabeledContent("Main folder") {
                            Text(draft.destinationEndpoint?.localPath.isEmpty == false
                                ? draft.destinationEndpoint?.localPath ?? "Not selected"
                                : "Not selected")
                                .foregroundStyle(draft.destinationEndpoint?.localPath.isEmpty == false ? .primary : .secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Label("Downloads: Synced Files", systemImage: "folder")
                            Label("Processed copies: Processed Files", systemImage: "folder")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }

                    Toggle(
                        "Sort pictures into per Photographer sub-folders",
                        isOn: sortProcessedFilesByPhotographerBinding
                    )

                    if currentMetadataAutomation?.isEnabled != true {
                        Text("These folder preferences will be saved. Files will sync normally and stay at their source until automatic metadata is configured and enabled. Photographer sorting applies only to successfully tagged files.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Text("After the synced and processed copies are verified, the original is removed from its source. Metadata skips, failures, and processed-file collisions leave the source untouched.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    LabeledContent("Post-processing") {
                        Text("Keep source files in place").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var processingSettings: some View {
        Form {
            Section("Auto draft editing") {
                Toggle("Auto-draft incoming photos", isOn: autoDraftEnabledBinding)
                    .disabled(draft.metadataAutoDraft == nil && !hasLocalOneWayTarget)
                    .accessibilityIdentifier("auto-draft-enabled")

                if let autoDraft = draft.metadataAutoDraft {
                    Picker("Output", selection: autoDraftOutputModeBinding) {
                        ForEach(AutoDraftOutputMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("auto-draft-output-mode")

                    Text(autoDraft.outputMode.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Toggle("Face-aware exposure", isOn: autoDraftFaceDetectionBinding)
                        .accessibilityIdentifier("auto-draft-face-detection")

                    Text("Uses Aagedal Photo Agent's face-aware solver for white balance (including vectorscope skin-tone tint), exposure, contrast, tone, and saturation. Existing manual Camera Raw edits are always preserved.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if !hasLocalOneWayTarget {
                    Text("Automatic draft editing is available for one-way jobs whose destination is a local folder.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Automatically balances white balance, exposure, tone, and saturation for incoming unedited photos — either as non-destructive Camera Raw XMP, rendered edited JPEGs, or both.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let autoDraft = draft.metadataAutoDraft, autoDraft.rendersEditedCopies {
                Section("Auto Edited JPEG output") {
                    Picker("Save rendered photos to", selection: autoDraftRenderedLocationBinding) {
                        ForEach(AutoDraftRenderedLocation.allCases) { location in
                            Text(location.title).tag(location)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("auto-draft-rendered-location")

                    switch autoDraft.renderedLocation {
                    case .autoEditedSubfolder:
                        LabeledContent("Output folder") {
                            Text(draft.autoEditedDisplayPath ?? "Destination / \(ManagedOutputFolder.autoEdited.directoryName)")
                                .foregroundStyle(draft.autoEditedDisplayPath != nil ? .primary : .secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    case .customFolder:
                        LabeledContent("Custom folder") {
                            HStack {
                                Text(customAutoEditedFolderPath)
                                    .foregroundStyle(autoDraft.renderedFolder?.localPath.isEmpty == false ? .primary : .secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Button("Choose…") { folderPicker.present(.autoEditedFolder) }
                                    .accessibilityIdentifier("auto-draft-choose-folder")
                            }
                        }
                    }

                    LabeledContent("JPEG quality") {
                        HStack {
                            Slider(
                                value: autoDraftJPEGQualityBinding,
                                in: Double(MetadataAutoDraftSettings.minimumJPEGQuality)...Double(MetadataAutoDraftSettings.maximumJPEGQuality)
                            )
                            .frame(width: 200)
                            Text("\(autoDraft.jpegQuality)%")
                                .monospacedDigit()
                                .frame(width: 44, alignment: .trailing)
                        }
                    }
                    .accessibilityIdentifier("auto-draft-jpeg-quality")

                    Picker("Max resolution", selection: autoDraftMaxLongEdgeBinding) {
                        ForEach(autoDraftMaxLongEdgeChoices, id: \.self) { edge in
                            Text(edge == 0 ? "Original" : "\(edge) px long edge").tag(edge)
                        }
                    }
                    .accessibilityIdentifier("auto-draft-max-long-edge")

                    Toggle("Add standard _aftp_edited suffix", isOn: autoDraftAddStandardSuffixBinding)
                        .accessibilityIdentifier("auto-draft-standard-suffix")

                    TextField("Custom filename suffix", text: autoDraftCustomFilenameSuffixBinding, prompt: Text("Optional, e.g. _EDITED"))
                        .accessibilityIdentifier("auto-draft-custom-suffix")

                    if autoDraft.addStandardFilenameSuffix || !autoDraft.customFilenameSuffix.isEmpty {
                        let example = AutoDevelopImageRenderer.renderedRelativePath(
                            for: "TA_001.JPG",
                            allCandidatePaths: ["TA_001.JPG"],
                            settings: autoDraft
                        )
                        LabeledContent("Filename example", value: "TA_001.JPG → \(example)")
                    }

                    Text("Adds suffix text before .jpg (and after RAW/JPEG disambiguators). Enable “Ignore _aftp_edited files” in File Filtering when uploading rendered JPEGs back to the same server.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Toggle("Add aftp_edited keyword", isOn: autoDraftAddStandardEditedKeywordBinding)
                        .accessibilityIdentifier("auto-draft-standard-edited-keyword")
                    Text("Appends the aftp_edited keyword to IPTC and XMP on rendered Auto Edited JPEGs only. Off by default.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    PlainKeywordsEditor(
                        title: "Additional keywords",
                        keywords: autoDraftRenderedKeywordsBinding,
                        footnote: "Press Return, or type a comma or semicolon, to add custom keywords to rendered Auto Edited JPEGs only.",
                        identifierPrefix: "auto-draft-rendered-keywords"
                    )

                    VStack(alignment: .leading, spacing: 6) {
                        TextField(
                            "Append to description",
                            text: autoDraftRenderedDescriptionSuffixBinding,
                            prompt: Text("Optional text, e.g. (Auto edited)"),
                            axis: .vertical
                        )
                        .lineLimit(1...3)
                        .accessibilityIdentifier("auto-draft-rendered-description-suffix")

                        let suffix = autoDraft.normalizedRenderedDescriptionSuffix
                        if suffix.utf8.count > MetadataAutoDraftSettings.maximumRenderedDescriptionSuffixUTF8Bytes {
                            Label(
                                MetadataAutoDraftSettingsError.renderedDescriptionSuffixTooLong.localizedDescription,
                                systemImage: "exclamationmark.triangle"
                            )
                            .font(.caption)
                            .foregroundStyle(.orange)
                        } else if !MetadataAutoDraftSettings.isValidXMLText(suffix) {
                            Label(
                                MetadataAutoDraftSettingsError.invalidRenderedMetadataText.localizedDescription,
                                systemImage: "exclamationmark.triangle"
                            )
                            .font(.caption)
                            .foregroundStyle(.orange)
                        } else if !suffix.isEmpty {
                            let example = AutoDevelopImageRenderer.appendingDescriptionSuffix(suffix, to: "Main description.")
                            Text("Appended to rendered Auto Edited JPEGs only with an automatic space. Example: “\(example)”")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Optional text appended to IPTC and XMP description on rendered Auto Edited JPEGs only, with an automatic space after any existing description.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Text("Renders sRGB JPEGs with Aagedal Photo Agent's Metal develop pipeline, copies EXIF (preserving capture date), IPTC, and XMP metadata, and stamps the file modification date to the render time.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let autoDraft = draft.metadataAutoDraft {
                Section("Photographers") {
                    let photographers = autoDraftKnownPhotographers
                    if !photographers.isEmpty {
                        let enabledCount = photographers.filter { !autoDraft.isExcluded(photographer: $0) }.count
                        DisclosureGroup("Photographers (\(enabledCount) of \(photographers.count) enabled)") {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(photographers) { photographer in
                                    HStack {
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(photographer.photographerName)
                                            if !photographer.formattedFilenamePrefixes.isEmpty {
                                                Text(photographer.formattedFilenamePrefixes)
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer()
                                        if photographer.disablesAutoDraft {
                                            Text("Disabled in profile")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        } else {
                                            Toggle(
                                                "Enable auto draft for \(photographer.photographerName)",
                                                isOn: autoDraftPhotographerBinding(for: photographer.id)
                                            )
                                            .labelsHidden()
                                            .toggleStyle(.switch)
                                            .controlSize(.small)
                                        }
                                    }
                                }
                            }
                            .padding(.top, 4)
                        }
                        .accessibilityIdentifier("auto-draft-photographers")
                    } else {
                        Text("Add photographers in Settings → Photographers or Metadata Programming to turn off auto draft per photographer.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var fileSettings: some View {
        Form {
            Section("File filter") {
                Picker("Quick filter", selection: $session.draft.filter.preset) {
                    ForEach(FilterPreset.allCases) { Text($0.title).tag($0) }
                }
                if draft.filter.preset == .custom {
                    TextField("Extensions", text: $session.draft.filter.customExtensions, prompt: Text("jpg, jpeg, cr3, nef"))
                    Text("Separate extensions with commas or spaces.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Use Metadata Programming photographers", isOn: Binding(
                    get: { session.draft.filter.usesMetadataProgrammingPhotographers },
                    set: { session.draft.filter.usesMetadataProgrammingPhotographers = $0 }
                ))
                .accessibilityIdentifier("use-metadata-programming-filter")
                .help("For server-to-local jobs, use the camera filename initials of photographers on today's Metadata Programming track. An empty day downloads no files.")
                if draft.filter.usesMetadataProgrammingPhotographers {
                    Text("Only server filenames matching photographers on today's programmed day are downloaded. An overlapping clip also counts. Changes to Metadata Programming take effect on the next sync; an empty day selects no files.")
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("metadata-programming-filter-explanation")
                } else {
                    TextField("Photographer initials", text: filenameFilterBinding(\.photographerInitials), prompt: Text("JAD, TA"))
                    Text("Only sync filenames starting with these initials, using the same matching rule as the photographer library. Separate initials with commas; leave blank for all photographers. Matching ignores capitalization.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                TextField("Ignore filename prefixes", text: filenameFilterBinding(\.excludedFilenamePrefixes), prompt: Text("EDITED_"))
                TextField("Ignore filename suffixes", text: filenameFilterBinding(\.excludedFilenameSuffixes), prompt: Text("_EDITED, _SENT"))
                Text("Separate exclusions with commas. Suffixes match before the extension, for example _EDITED excludes TA_001_EDITED.JPG. Exclusions take priority over photographer matching and also apply to local cleanup.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Ignore _aftpsync uploads", isOn: Binding(
                    get: { session.draft.filter.ignoresAFTPSyncUploads },
                    set: { session.draft.filter.ignoresAFTPSyncUploads = $0 }
                ))
                Text("Skips files ending in _aftpsync before the extension, including uploads from other app users. Off by default.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Ignore _aftp_edited files", isOn: Binding(
                    get: { session.draft.filter.ignoresAFTPEditedFiles },
                    set: { session.draft.filter.ignoresAFTPEditedFiles = $0 }
                ))
                .accessibilityIdentifier("ignore-aftp-edited-toggle")
                Text("Skips files ending in _aftp_edited (or _aftp_edited_aftpsync) before the extension. Enable this when Auto Edited JPEGs are uploaded back to the same server. Off by default.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Skip originals that already have an _aftp_edited copy", isOn: Binding(
                    get: { session.draft.filter.skipsOriginalsWithAFTPEditedSibling },
                    set: { session.draft.filter.skipsOriginalsWithAFTPEditedSibling = $0 }
                ))
                .accessibilityIdentifier("skip-originals-with-edited-sibling-toggle")
                Text("Skips downloading a photo when the same source folder already contains a matching _aftp_edited JPEG. Useful across multiple stations or after resetting local files. Off by default.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Ignore sub-folders", isOn: Binding(
                    get: { session.draft.filter.ignoresSubfolders },
                    set: { session.draft.filter.ignoresSubfolders = $0 }
                ))
                .accessibilityIdentifier("ignore-subfolders-toggle")
                Text("Only sync files directly inside the selected folder and skip all sub-folders. Also applies to local cleanup and metadata reprocessing. Off by default.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Include hidden files", isOn: $session.draft.filter.includeHiddenFiles)
                Picker("File age", selection: recentHoursBinding) {
                    ForEach(FileAgeChoices.hours(including: draft.filter.recentHours), id: \.self) { hours in
                        Text(FileAgeChoices.title(for: hours)).tag(hours ?? 0)
                            .disabled(hours == nil && draft.targetCleanup != nil)
                    }
                }
            }

            if draft.supportsUploadNaming || draft.uploadNaming?.isEnabled == true {
                Section("Upload filenames & metadata") {
                    Toggle("Add standard _aftpsync suffix", isOn: uploadStandardSuffixBinding)
                    Text("Adds _aftpsync after any custom suffix and before the extension. Enable “Ignore _aftpsync uploads” on download jobs to exclude marked uploads from all users. Off by default.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Add aftp_sync keyword", isOn: uploadSyncKeywordBinding)
                        .accessibilityIdentifier("upload-sync-keyword-toggle")
                    Text("Appends the aftp_sync keyword to IPTC and XMP on uploaded photo copies (or XMP sidecars for RAW). Local source files stay untouched. Off by default.")
                        .font(.caption).foregroundStyle(.secondary)
                    TextField("Upload prefix", text: uploadNamingBinding(\.prefix), prompt: Text("EDITED_"))
                    TextField("Upload suffix", text: uploadNamingBinding(\.suffix), prompt: Text("_EDITED"))
                    if let example = try? (draft.uploadNaming ?? UploadNaming()).relativePath(for: "TA_001.JPG") {
                        LabeledContent("Example", value: "TA_001.JPG → \(example)")
                    }
                    Text("Adds text to the server copy, with the suffix before the extension. Local filenames stay unchanged. RAW files and their XMP companions receive the same prefix and suffix. Leave both fields blank and the standard suffix off to keep original names.")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("When uploading back to the download server, add the same prefix or suffix to the download job’s filename exclusions to prevent return copies from downloading again. Use separate one-way jobs.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("Deletion") {
                Toggle("Automatically delete old files from the local target", isOn: targetCleanupBinding)
                    .disabled(draft.targetCleanup == nil && !hasLocalOneWayTarget)

                if draft.targetCleanup != nil {
                    Picker("Delete target files older than", selection: targetCleanupHoursBinding) {
                        ForEach(Self.targetCleanupPresets, id: \.self) { hours in
                            targetCleanupLabel(hours: hours)
                                .tag(hours)
                                .disabled(hours <= (draft.filter.recentHours ?? 0))
                        }
                        if let hours = draft.targetCleanup?.olderThanHours,
                           !Self.targetCleanupPresets.contains(hours) {
                            targetCleanupLabel(hours: hours)
                                .tag(hours)
                                .disabled(hours <= (draft.filter.recentHours ?? 0))
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityLabel("Target cleanup age")
                    Text("Cleanup removes only matching file types from the local target and never touches the source. RAW files and their XMP sidecars are removed together. The deletion age must be greater than the source file-age window.")
                        .font(.caption).foregroundStyle(.secondary)
                    if draft.metadataAutoDraft?.rendersEditedCopies == true {
                        let effectiveAutoEditedHours = draft.effectiveAutoEditedCleanupHours(considering: store.jobs)
                        if let effectiveAutoEditedHours {
                            if effectiveAutoEditedHours != draft.targetCleanup?.olderThanHours {
                                Text("Rendered Auto Edited JPEGs in the shared folder follow the longest retention rule across jobs (\(effectiveAutoEditedHours) hours).")
                                    .font(.caption).foregroundStyle(.secondary)
                            } else {
                                Text("Rendered Auto Edited JPEGs also follow this automatic deletion age.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        } else {
                            Text("Auto Edited folder cleanup is paused because another job writing to the same folder keeps files indefinitely.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } else if !hasLocalOneWayTarget {
                    Text("Automatic cleanup is available for one-way jobs whose target is a local folder.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    LabeledContent("Deletion policy") {
                        Text("Never delete files").foregroundStyle(.secondary)
                    }
                }

            }
        }
        .formStyle(.grouped)
    }

    private var matchingContentVerificationBinding: Binding<Bool> {
        Binding(
            get: { draft.verifiesMatchingFileContents },
            set: { draft.verifiesMatchingFileContents = $0 }
        )
    }

    @ViewBuilder
    private var syncStatusSection: some View {
        Section("Sync status") {
            if case .failed(let message, let retryAt) = currentPhase {
                Label("Sync failed", systemImage: "exclamationmark.triangle.fill")
                    .labelStyle(AccessibleStatusLabelStyle(symbolColor: .red))
                Text(message)
                    .font(.callout)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let retryAt {
                    Label(
                        "Automatic retry \(retryAt.formatted(date: .omitted, time: .shortened))",
                        systemImage: "clock.arrow.circlepath"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                if let suggestion = recoverySuggestion(for: message) {
                    Text(suggestion)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button("Retry Now", systemImage: "arrow.clockwise") {
                        if save() { store.runNow(draft.id) }
                    }
                    .disabled(store.isJobBusy(draft.id))
                    Button("Copy Error", systemImage: "doc.on.doc") {
                        copyToPasteboard(message)
                    }
                }
            } else if case .syncing = currentPhase {
                Label("Syncing…", systemImage: "arrow.triangle.2.circlepath")
            } else if !syncFailureHistory.isEmpty {
                if case .succeeded = currentPhase {
                    Label("The latest sync completed.", systemImage: "checkmark.circle.fill")
                        .labelStyle(AccessibleStatusLabelStyle(symbolColor: .green))
                } else {
                    Label("Previous sync errors are available below.", systemImage: "clock.arrow.circlepath")
                        .foregroundStyle(.secondary)
                }
            }

            if !syncFailureHistory.isEmpty {
                DisclosureGroup(
                    "Recent error log (\(syncFailureHistory.count))",
                    isExpanded: $showSyncFailureHistory
                ) {
                    ScrollView {
                        // Keep selectable error text out of lazy view recycling to avoid
                        // vertically flipped messages after repeated history updates.
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(syncFailureHistory) { failure in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(failure.occurredAt.formatted(date: .abbreviated, time: .standard))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Text(failure.message)
                                        .font(.caption)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                if failure.id != syncFailureHistory.last?.id { Divider() }
                            }
                        }
                    }
                    .frame(minHeight: 90, idealHeight: 180, maxHeight: 240)

                    HStack {
                        Button("Copy Latest Error") {
                            if let message = syncFailureHistory.first?.message {
                                copyToPasteboard(message)
                            }
                        }
                        Spacer()
                        Button("Clear Error Log", role: .destructive) {
                            store.clearSyncFailureHistory(for: draft.id)
                        }
                    }
                }
            }
        }
    }

    private var currentPhase: JobPhase {
        store.phases[draft.id] ?? .stopped
    }

    private var syncFailureHistory: [SyncFailureRecord] {
        store.syncFailureHistory(for: draft.id)
    }

    private var shouldShowSyncStatus: Bool {
        if case .failed = currentPhase { return true }
        if case .syncing = currentPhase { return true }
        return !syncFailureHistory.isEmpty
    }

    private func recoverySuggestion(for message: String) -> String? {
        let lowercased = message.lowercased()
        if lowercased.contains("timed out connecting") {
            return "Check this Mac’s network or VPN and whether the server is reachable. No download or sub-folder sorting had started when this connection failed."
        }
        if lowercased.contains("processed folder already contains") {
            return "A different file is already using the intended processed path. The app will automatically finish recovery when an existing processed copy is byte-for-byte identical; otherwise it leaves both files untouched for review."
        }
        if lowercased.contains("password") || lowercased.contains("authentication") || lowercased.contains("login") {
            return "Check the saved username and password, then retry the job."
        }
        if lowercased.contains("permission") || lowercased.contains("access") {
            return "Review the source and destination permissions, then retry the job."
        }
        return nil
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // A stepped macOS slider draws a tick for every second, which looks like
    // an extra line at this range. Round the value without drawing tick marks.
    private var intervalSecondsBinding: Binding<Double> {
        Binding(
            get: { session.draft.intervalSeconds },
            set: { session.draft.intervalSeconds = $0.rounded() }
        )
    }

    private var intervalLabel: String {
        let seconds = Int(draft.intervalSeconds)
        if seconds < 60 { return "\(seconds) sec" }
        let remainder = seconds % 60
        return remainder == 0 ? "\(seconds / 60) min" : "\(seconds / 60)m \(remainder)s"
    }

    private var destinationLocationTitle: String {
        if draft.direction == .bidirectional { return "Location B" }
        return draft.usesManagedFolderStructure ? "Main Folder" : "Destination"
    }

    private var customProcessedFolderPath: String {
        guard let path = draft.processedFolder?.localPath, !path.isEmpty else { return "Not selected" }
        return path
    }

    private var savedJob: SyncJob? {
        store.jobs.first { $0.id == draft.id }
    }

    private var resetUnavailableReason: String? {
        guard let savedJob else { return "Save this job before resetting it." }
        guard draft == savedJob else { return "Save or discard the current changes before resetting this job." }
        if isPreparingReset { return "Preparing the reset preview." }
        if store.isJobBusy(draft.id) { return "Wait for the current job operation to finish." }
        return JobResetService.validationMessage(for: savedJob)
    }

    private var resetConfirmationMessage: String {
        guard let review = resetReview else { return "Review Reset Job again before deleting any downloads." }
        let path = review.preview.downloadFolderPath
        let fileCount = review.preview.filesToDelete
        let fileDescription = fileCount == 1 ? "1 file" : "\(fileCount) files"
        let folderWarning: String
        if review.preview.deletesWholeManagedFolder {
            folderWarning = "Reset will permanently delete \(fileDescription) currently inside \(path). Processed Files and the source will not be changed."
        } else {
            folderWarning = "Reset will permanently delete \(fileDescription) recorded as downloads created by this job in \(path). Other files and the source will not be changed."
        }
        return "\(folderWarning) Transfer counts, metadata audit entries, error history, and saved source signatures will also be cleared. The job will be stopped and disabled at login. This cannot be undone."
    }

    private func invalidateChangedResetReview() {
        guard let review = resetReview, draft != review.job || savedJob != review.job else { return }
        showResetConfirmation = false
        resetReview = nil
    }

    private func filenameFilterBinding(_ keyPath: WritableKeyPath<FileFilter, String?>) -> Binding<String> {
        Binding(
            get: { session.draft.filter[keyPath: keyPath] ?? "" },
            set: { session.draft.filter[keyPath: keyPath] = $0.isEmpty ? nil : $0 }
        )
    }

    private func uploadNamingBinding(_ keyPath: WritableKeyPath<UploadNaming, String>) -> Binding<String> {
        Binding(
            get: { (session.draft.uploadNaming ?? UploadNaming())[keyPath: keyPath] },
            set: {
                var naming = session.draft.uploadNaming ?? UploadNaming()
                naming[keyPath: keyPath] = $0
                session.draft.uploadNaming = naming.isEnabled ? naming : nil
            }
        )
    }

    private var uploadStandardSuffixBinding: Binding<Bool> {
        Binding(
            get: { session.draft.uploadNaming?.addsStandardSuffix ?? false },
            set: {
                var naming = session.draft.uploadNaming ?? UploadNaming()
                naming.addsStandardSuffix = $0
                session.draft.uploadNaming = naming.isEnabled ? naming : nil
            }
        )
    }

    private var uploadSyncKeywordBinding: Binding<Bool> {
        Binding(
            get: { session.draft.uploadNaming?.addsSyncKeyword ?? false },
            set: {
                var naming = session.draft.uploadNaming ?? UploadNaming()
                naming.addsSyncKeyword = $0
                session.draft.uploadNaming = naming.isEnabled ? naming : nil
            }
        )
    }

    private var metadataStatus: String {
        guard let metadata = currentMetadataAutomation else { return "Not configured" }
        let profiles = metadata.photographers.count == 1
            ? "1 photographer"
            : "\(metadata.photographers.count) photographers"
        return metadata.isEnabled ? "On · \(profiles)" : "Off · \(profiles)"
    }

    private var faceRecognitionEnabledBinding: Binding<Bool> {
        Binding(
            get: { draft.metadataFaceRecognition != nil },
            set: { enabled in
                if enabled {
                    if draft.metadataFaceRecognition == nil {
                        draft.metadataFaceRecognition = MetadataFaceRecognitionSettings()
                    }
                } else {
                    draft.metadataFaceRecognition = nil
                }
            }
        )
    }

    private var faceRecognitionKeywordsBinding: Binding<Bool> {
        Binding(
            get: { draft.metadataFaceRecognition?.appendToKeywords ?? false },
            set: { enabled in
                guard draft.metadataFaceRecognition != nil else { return }
                draft.metadataFaceRecognition?.appendToKeywords = enabled
            }
        )
    }

    private var autoDraftEnabledBinding: Binding<Bool> {
        Binding(
            get: { draft.metadataAutoDraft != nil },
            set: { enabled in
                if enabled {
                    if draft.metadataAutoDraft == nil {
                        draft.metadataAutoDraft = MetadataAutoDraftSettings()
                    }
                } else {
                    draft.metadataAutoDraft = nil
                }
            }
        )
    }

    private var autoDraftOutputModeBinding: Binding<AutoDraftOutputMode> {
        Binding(
            get: { draft.metadataAutoDraft?.outputMode ?? .xmpOnly },
            set: { outputMode in
                guard draft.metadataAutoDraft != nil else { return }
                draft.metadataAutoDraft?.outputMode = outputMode
                if outputMode.rendersEditedCopies,
                   draft.metadataAutoDraft?.renderedLocation == .customFolder,
                   draft.metadataAutoDraft?.renderedFolder?.localPath.isEmpty != false {
                    draft.metadataAutoDraft?.renderedFolder = .local
                    folderPicker.present(.autoEditedFolder)
                }
            }
        )
    }

    private var autoDraftRenderedLocationBinding: Binding<AutoDraftRenderedLocation> {
        Binding(
            get: { draft.metadataAutoDraft?.renderedLocation ?? .autoEditedSubfolder },
            set: { location in
                guard draft.metadataAutoDraft != nil else { return }
                draft.metadataAutoDraft?.renderedLocation = location
                if location == .customFolder, draft.metadataAutoDraft?.renderedFolder?.localPath.isEmpty != false {
                    draft.metadataAutoDraft?.renderedFolder = .local
                    folderPicker.present(.autoEditedFolder)
                }
            }
        )
    }

    private var autoDraftJPEGQualityBinding: Binding<Double> {
        Binding(
            get: { Double(draft.metadataAutoDraft?.jpegQuality ?? MetadataAutoDraftSettings.defaultJPEGQuality) },
            set: { value in
                guard draft.metadataAutoDraft != nil else { return }
                draft.metadataAutoDraft?.jpegQuality = min(
                    max(Int(value.rounded()), MetadataAutoDraftSettings.minimumJPEGQuality),
                    MetadataAutoDraftSettings.maximumJPEGQuality
                )
            }
        )
    }

    private var autoDraftMaxLongEdgeBinding: Binding<Int> {
        Binding(
            get: { draft.metadataAutoDraft?.maxLongEdge ?? 0 },
            set: { value in
                guard draft.metadataAutoDraft != nil else { return }
                draft.metadataAutoDraft?.maxLongEdge = value == 0 ? nil : value
            }
        )
    }

    private var autoDraftRenderedKeywordsBinding: Binding<[String]> {
        Binding(
            get: { draft.metadataAutoDraft?.renderedKeywords ?? [] },
            set: { keywords in
                guard draft.metadataAutoDraft != nil else { return }
                draft.metadataAutoDraft?.renderedKeywords = MetadataAutoDraftSettings.normalizedKeywords(keywords)
            }
        )
    }

    private var autoDraftRenderedDescriptionSuffixBinding: Binding<String> {
        Binding(
            get: { draft.metadataAutoDraft?.renderedDescriptionSuffix ?? "" },
            set: { suffix in
                guard draft.metadataAutoDraft != nil else { return }
                draft.metadataAutoDraft?.renderedDescriptionSuffix = suffix
            }
        )
    }

    private var autoDraftAddStandardSuffixBinding: Binding<Bool> {
        Binding(
            get: { draft.metadataAutoDraft?.addStandardFilenameSuffix ?? false },
            set: { enabled in
                guard draft.metadataAutoDraft != nil else { return }
                draft.metadataAutoDraft?.addStandardFilenameSuffix = enabled
            }
        )
    }

    private var autoDraftAddStandardEditedKeywordBinding: Binding<Bool> {
        Binding(
            get: { draft.metadataAutoDraft?.addStandardEditedKeyword ?? false },
            set: { enabled in
                guard draft.metadataAutoDraft != nil else { return }
                draft.metadataAutoDraft?.addStandardEditedKeyword = enabled
            }
        )
    }

    private var autoDraftCustomFilenameSuffixBinding: Binding<String> {
        Binding(
            get: { draft.metadataAutoDraft?.customFilenameSuffix ?? "" },
            set: { suffix in
                guard draft.metadataAutoDraft != nil else { return }
                draft.metadataAutoDraft?.customFilenameSuffix = suffix
            }
        )
    }

    private var triggerableJobs: [SyncJob] {
        store.jobs
            .filter { candidate in
                candidate.id != draft.id && !draft.wouldCreateTriggerCycle(triggering: candidate.id, in: store.jobs)
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var triggeredJobBinding: Binding<UUID?> {
        Binding(
            get: { draft.triggeredJobID },
            set: { draft.triggeredJobID = $0 }
        )
    }

    private var currentLoopPreventionWarnings: [SyncJob.LoopPreventionWarning] {
        draft.loopPreventionWarnings(against: store.jobs, serverProfiles: store.serverProfiles)
    }

    private func quickFixTitle(for quickFix: SyncJob.LoopPreventionWarning.QuickFix) -> String {
        switch quickFix {
        case .enableIgnoreAFTPEditedFiles:
            "Turn On Ignore _aftp_edited"
        case .enableEditedSuffixAndIgnore:
            "Enable _aftp_edited Protection"
        }
    }

    private func applyLoopQuickFix(_ quickFix: SyncJob.LoopPreventionWarning.QuickFix) {
        switch quickFix {
        case .enableIgnoreAFTPEditedFiles:
            draft.filter.ignoresAFTPEditedFiles = true
        case .enableEditedSuffixAndIgnore:
            draft.metadataAutoDraft?.addStandardFilenameSuffix = true
            draft.filter.ignoresAFTPEditedFiles = true
        }
    }

    private var autoDraftMaxLongEdgeChoices: [Int] {
        var choices = MetadataAutoDraftSettings.maxLongEdgePresets.map { $0 ?? 0 }
        if let custom = draft.metadataAutoDraft?.maxLongEdge, !choices.contains(custom) {
            choices.append(custom)
        }
        return choices
    }

    private var customAutoEditedFolderPath: String {
        guard let path = draft.metadataAutoDraft?.renderedFolder?.localPath, !path.isEmpty else {
            return "Not selected"
        }
        return path
    }

    private var autoDraftFaceDetectionBinding: Binding<Bool> {
        Binding(
            get: { draft.metadataAutoDraft?.useFaceDetection ?? true },
            set: { enabled in
                guard draft.metadataAutoDraft != nil else { return }
                draft.metadataAutoDraft?.useFaceDetection = enabled
            }
        )
    }

    private var autoDraftKnownPhotographers: [PhotographerProfile] {
        SyncJob.mergedPhotographers(
            automation: currentMetadataAutomation,
            knownPhotographers: store.photographerLibrary
        ).sorted {
            $0.photographerName.localizedStandardCompare($1.photographerName) == .orderedAscending
        }
    }

    private func autoDraftPhotographerBinding(for photographerID: UUID) -> Binding<Bool> {
        Binding(
            get: { !(draft.metadataAutoDraft?.isExcludedInJob(photographerID: photographerID) ?? false) },
            set: { enabled in
                guard draft.metadataAutoDraft != nil else { return }
                draft.metadataAutoDraft?.setExcludedInJob(!enabled, photographerID: photographerID)
            }
        )
    }

    private var currentMetadataAutomation: MetadataAutomation? {
        store.jobs.first(where: { $0.id == draft.id })?.metadataAutomation
    }

    private var recentHoursBinding: Binding<Int> {
        Binding(
            get: { draft.filter.recentHours ?? 0 },
            set: { value in
                guard value > 0 || draft.targetCleanup == nil else { return }
                draft.filter.recentHours = value == 0 ? nil : value
                if value > 0, let cleanup = draft.targetCleanup, cleanup.olderThanHours <= value {
                    draft.targetCleanup?.olderThanHours = preferredCleanupHours(after: value)
                }
            }
        )
    }

    private var startOnAppLaunchBinding: Binding<Bool> {
        Binding(
            get: { draft.startsOnAppLaunch },
            set: { draft.startsOnAppLaunch = $0 }
        )
    }

    private var latestSessionTransferCountBinding: Binding<Bool> {
        Binding(
            get: { draft.showsLatestSessionTransferCountOnly },
            set: { draft.showsLatestSessionTransferCountOnly = $0 }
        )
    }

    private var processedFolderEnabledBinding: Binding<Bool> {
        Binding(
            get: { draft.movesProcessedFiles },
            set: { enabled in
                if enabled {
                    if !draft.movesProcessedFiles {
                        draft.processedFilesLocation = .processedSubfolder
                    }
                } else {
                    draft.processedFolder = nil
                    draft.processedFilesLocation = nil
                    draft.sortsProcessedFilesByPhotographer = false
                }
            }
        )
    }

    private var processedFilesLocationBinding: Binding<ProcessedFilesLocation> {
        Binding(
            get: { draft.effectiveProcessedFilesLocation },
            set: { location in
                draft.processedFilesLocation = location
                if location == .customFolder, draft.processedFolder?.localPath.isEmpty != false {
                    draft.processedFolder = .local
                    folderPicker.present(.processedFolder)
                }
            }
        )
    }

    private var sortProcessedFilesByPhotographerBinding: Binding<Bool> {
        Binding(
            get: { draft.sortsProcessedFilesByPhotographer },
            set: { draft.sortsProcessedFilesByPhotographer = $0 }
        )
    }

    @ViewBuilder
    private var directionControl: some View {
        VStack {
            Spacer()
            if draft.direction == .bidirectional {
                Image(systemName: "arrow.left.arrow.right")
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Two-way sync")
            } else {
                Button(action: swapSourceAndDestination) {
                    Image(systemName: "arrow.left.arrow.right")
                }
                .buttonStyle(.borderless)
                .help("Swap Source and Destination")
                .accessibilityLabel("Swap Source and Destination")
                .accessibilityHint("Exchanges the source and destination endpoints")
            }
            Spacer()
        }
        .font(.title3)
        .frame(width: 28)
        .frame(minHeight: 132)
    }

    private var twoWayBinding: Binding<Bool> {
        Binding(
            get: { draft.direction == .bidirectional },
            set: { enabled in
                if enabled, draft.direction == .rightToLeft {
                    let source = draft.right
                    draft.right = draft.left
                    draft.left = source

                    let sourcePassword = session.rightPassword
                    session.rightPassword = session.leftPassword
                    session.leftPassword = sourcePassword
                }
                draft.direction = enabled ? .bidirectional : .leftToRight
            }
        )
    }

    private var firstEndpointBinding: Binding<Endpoint> {
        Binding(
            get: { draft.direction == .rightToLeft ? draft.right : draft.left },
            set: {
                if draft.direction == .rightToLeft { draft.right = $0 }
                else { draft.left = $0 }
            }
        )
    }

    private var secondEndpointBinding: Binding<Endpoint> {
        Binding(
            get: { draft.direction == .rightToLeft ? draft.left : draft.right },
            set: {
                if draft.direction == .rightToLeft { draft.left = $0 }
                else { draft.right = $0 }
            }
        )
    }

    private var firstPasswordBinding: Binding<String> {
        Binding(
            get: { draft.direction == .rightToLeft ? session.rightPassword : session.leftPassword },
            set: {
                if draft.direction == .rightToLeft { session.rightPassword = $0 }
                else { session.leftPassword = $0 }
            }
        )
    }

    private var secondPasswordBinding: Binding<String> {
        Binding(
            get: { draft.direction == .rightToLeft ? session.leftPassword : session.rightPassword },
            set: {
                if draft.direction == .rightToLeft { session.leftPassword = $0 }
                else { session.rightPassword = $0 }
            }
        )
    }

    private func swapSourceAndDestination() {
        draft.direction = draft.direction == .rightToLeft ? .leftToRight : .rightToLeft
    }

    private var hasLocalOneWayTarget: Bool {
        guard draft.direction != .bidirectional else { return false }
        let target = draft.direction == .leftToRight ? draft.right : draft.left
        return target.kind == .local
    }

    private var targetCleanupBinding: Binding<Bool> {
        Binding(
            get: { draft.targetCleanup != nil },
            set: { enabled in
                if enabled {
                    let sourceHours = draft.filter.recentHours ?? 1
                    draft.filter.recentHours = sourceHours
                    draft.targetCleanup = TargetCleanup(olderThanHours: preferredCleanupHours(after: sourceHours))
                } else {
                    draft.targetCleanup = nil
                }
            }
        )
    }

    private static let targetCleanupPresets = [3, 10, 24, 72, 336, 720]

    private func preferredCleanupHours(after sourceHours: Int) -> Int {
        Self.targetCleanupPresets.first { $0 > sourceHours } ?? (sourceHours + 1)
    }

    private var targetCleanupHoursBinding: Binding<Int> {
        Binding(
            get: { draft.targetCleanup?.olderThanHours ?? 3 },
            set: { hours in
                guard hours > (draft.filter.recentHours ?? 0) else { return }
                draft.targetCleanup?.olderThanHours = hours
            }
        )
    }

    private func targetCleanupLabel(hours: Int) -> Text {
        if hours == 1 { return Text("1 hour") }
        if hours > 24, hours.isMultiple(of: 24) {
            return Text("\(hours / 24) days")
        }
        return Text("\(hours) hours")
    }

    @discardableResult
    private func save() -> Bool {
        guard session.save(using: store) else {
            saveConfirmation = false
            return false
        }
        saveConfirmation = true
        Task {
            try? await Task.sleep(for: .seconds(3))
            saveConfirmation = false
        }
        return true
    }
}

/// Tracks the presentation and target of `JobDetailEditor`'s shared folder `.fileImporter`.
/// Keeping `isPresented` separate from `target` ensures SwiftUI's dismissal write
/// (`isPresented = false`, which runs before `onCompletion`) does not clear `target`
/// before the chosen folder is applied to the draft.
struct JobFolderPickerState: Equatable, Sendable {
    enum Target: Equatable, Sendable {
        case processedFolder
        case autoEditedFolder

        var alertTitle: String {
            switch self {
            case .processedFolder: "Processed Folder"
            case .autoEditedFolder: "Auto Edited Folder"
            }
        }
    }

    struct PickerError: Equatable, Sendable {
        let title: String
        let message: String
    }

    var isPresented = false
    private(set) var target: Target?

    mutating func present(_ target: Target) {
        self.target = target
        isPresented = true
    }

    mutating func cancel() {
        isPresented = false
        target = nil
    }

    mutating func apply(
        _ result: Result<[URL], Error>,
        to draft: inout SyncJob,
        makeBookmark: (URL) throws -> (data: Data, resolvedURL: URL) = FolderBookmark.create(for:)
    ) -> PickerError? {
        let activeTarget = target
        target = nil
        isPresented = false
        switch result {
        case .success(let urls):
            guard let url = urls.first, let activeTarget else { return nil }
            do {
                let bookmark = try makeBookmark(url)
                let endpoint = Endpoint(
                    kind: .local,
                    localPath: bookmark.resolvedURL.path,
                    bookmark: bookmark.data
                )
                switch activeTarget {
                case .processedFolder:
                    draft.processedFolder = endpoint
                    draft.processedFilesLocation = .customFolder
                case .autoEditedFolder:
                    draft.metadataAutoDraft?.renderedFolder = endpoint
                    draft.metadataAutoDraft?.renderedLocation = .customFolder
                }
                return nil
            } catch {
                return PickerError(
                    title: activeTarget.alertTitle,
                    message: "Folder access could not be saved: \(error.localizedDescription)"
                )
            }
        case .failure(let error):
            return PickerError(
                title: (activeTarget ?? .processedFolder).alertTitle,
                message: "The folder could not be selected: \(error.localizedDescription)"
            )
        }
    }
}
