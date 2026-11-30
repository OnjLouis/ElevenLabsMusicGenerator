import AppKit
import Foundation

struct AppNotice: Identifiable {
    let id = UUID()
    var title: String
    var message: String
}

enum MainControlFocus: Equatable { case model, outputFormat }

struct MainFocusRequest: Equatable {
    let id = UUID()
    let control: MainControlFocus
}

@MainActor
final class AppModel: ObservableObject {
    @Published var prompt: String = "" {
        didSet {
            scheduleDraftSave()
            filename.promptChanged(prompt)
        }
    }
    @Published private(set) var filename = FilenameSuggestionState(prompt: "")
    @Published var preferences = AppPreferences() {
        didSet { preferences.save() }
    }
    @Published var plan: CompositionPlan? = DraftStore.loadPlan() {
        didSet { DraftStore.savePlan(plan) }
    }
    @Published var planEnabled = false
    @Published var isBusy = false
    @Published var showConfirmation = false
    @Published var showPlanEditor = false
    @Published var showVideoSoundtrack = false
    @Published var notice: AppNotice?
    @Published var status: [String] = ["Ready."]
    @Published var balanceText = "Not checked yet. Press Command-R to refresh the balance."
    @Published var checkingBalance = false
    @Published var balanceFocusRequest = 0
    @Published var statusFocusRequest = 0
    @Published var completed: [URL] = []
    @Published var selectedOutput: URL?
    @Published var settingsTab = "General"
    private let playback = AudioPlayback()
    @Published var focusRequest: MainFocusRequest?

    private var promptDocument: URL?
    private var generationTask: Task<Void, Never>?
    private var draftTask: Task<Void, Never>?
    private var pendingRequest: GenerationRequest?
    private var pendingIndices: [Int] = []
    private var longMusicPrompt: String?
    private var soundEffectPrompt: String?
    private var checkedUpdatesOnLaunch = false
    private var checkingUpdates = false
    private var balanceRefreshPending = false
    private var skipNextModelDraftCapture = false
    private let service = MusicService()

    init() {
        var migratedMusicV1 = false
        preferences = AppPreferences.load { migratedMusicV1 = true }
        if migratedMusicV1 { status.append("Your saved Music v1 selection has changed to Music v2.5.") }
        planEnabled = plan != nil
        do {
            let drafts = try DraftStore.loadPrompts(activeEffects: selectedModel == .soundEffects)
            longMusicPrompt = drafts.music
            soundEffectPrompt = drafts.soundEffects
            prompt = selectedModel == .soundEffects ?
                (PromptInputLimiter.replacement("", range: NSRange(location: 0, length: 0), with: drafts.soundEffects, limit: GenerationRequest.soundEffectsPromptLimit) ?? drafts.soundEffects) : drafts.music
        } catch {
            status.append("The saved prompt drafts could not be loaded: \(error.localizedDescription)")
        }
        filename = FilenameSuggestionState(prompt: prompt)
    }

    func newPrompt() {
        guard !isBusy else { return }
        if !prompt.isEmpty || plan != nil {
            let alert = NSAlert()
            alert.messageText = "Start a new prompt?"
            alert.informativeText = "The current prompt and composition plan will be cleared. Save or export anything you want to keep first."
            alert.addButton(withTitle: "New Prompt")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        if isSoundEffect { soundEffectPrompt = "" }
        else { longMusicPrompt = "" }
        prompt = ""
        saveDrafts()
        filename.reset()
        promptDocument = nil
        plan = nil
        planEnabled = false
        addStatus("New prompt ready.")
    }

    var outputURL: URL { URL(fileURLWithPath: preferences.outputFolder, isDirectory: true) }
    var baseName: String { filename.value }
    var selectedModel: MusicModel { MusicModel(rawValue: preferences.model) ?? .v25 }
    var selectedFormat: AudioFormat { AudioFormat(rawValue: preferences.format) ?? .wav }
    var isSoundEffect: Bool { selectedModel == .soundEffects }
    var windowTitle: String { "ElevenLabs Music and Sound FX Generator - \(prompt.utf16.count) / \(isSoundEffect ? GenerationRequest.soundEffectsPromptLimit : 4100) characters" }
    var usesPlan: Bool { !isSoundEffect && planEnabled }

    func modelChanged(from oldValue: String, to newValue: String) {
        guard oldValue != newValue else { return }
        if skipNextModelDraftCapture {
            skipNextModelDraftCapture = false
            return
        }
        if oldValue == MusicModel.soundEffects.rawValue {
            soundEffectPrompt = prompt
        } else {
            longMusicPrompt = prompt
        }
        if newValue == MusicModel.soundEffects.rawValue {
            if let saved = soundEffectPrompt {
                prompt = PromptInputLimiter.replacement("", range: NSRange(location: 0, length: 0), with: saved, limit: GenerationRequest.soundEffectsPromptLimit) ?? saved
            } else if prompt.utf16.count > GenerationRequest.soundEffectsPromptLimit {
                prompt = PromptInputLimiter.replacement("", range: NSRange(location: 0, length: 0), with: prompt, limit: GenerationRequest.soundEffectsPromptLimit) ?? prompt
            }
        } else if let saved = longMusicPrompt {
            prompt = saved
        }
        flushDrafts()
    }

    func focus(_ control: MainControlFocus) {
        focusRequest = MainFocusRequest(control: control)
    }

    func setBaseNameFromUser(_ value: String) {
        filename.userChanged(value)
    }

    func addStatus(_ text: String) {
        status.append(text)
        if status.count > 100 { status.removeFirst(status.count - 100) }
    }

    private func scheduleDraftSave() {
        draftTask?.cancel()
        draftTask = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            saveDrafts()
        }
    }

    private func saveDrafts() {
        let drafts = PromptDrafts(
            music: isSoundEffect ? (longMusicPrompt ?? "") : prompt,
            soundEffects: isSoundEffect ? prompt : (soundEffectPrompt ?? ""))
        do { try DraftStore.savePrompts(drafts) }
        catch { addStatus("Could not save prompt drafts: \(error.localizedDescription)") }
    }

    func flushDrafts() {
        draftTask?.cancel()
        saveDrafts()
    }

    func openPrompt() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText, .json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let name = url.lastPathComponent.lowercased()
            if name.hasSuffix(".plan.json") || name.hasSuffix(".details.json") {
                try importPlan(url)
            } else if name.hasSuffix(".sfx.json") {
                let saved = try GenerationRequest.readSoundEffect(Data(contentsOf: url))
                guard saved.prompt.utf16.count <= GenerationRequest.soundEffectsPromptLimit else {
                    throw MusicError.validation("The sound effect prompt exceeds the 450-character limit.")
                }
                if !isSoundEffect {
                    longMusicPrompt = prompt
                    skipNextModelDraftCapture = true
                }
                preferences.model = MusicModel.soundEffects.rawValue
                preferences.effects = saved.effects
                preferences.format = saved.format.rawValue
                prompt = saved.prompt
                soundEffectPrompt = saved.prompt
                filename.openedDocument(named: String(url.lastPathComponent.dropLast(9)))
                promptDocument = nil
            } else if url.pathExtension.lowercased() == "json" {
                throw MusicError.validation("Choose a .plan.json or .details.json file for a composition plan, or a .sfx.json file for a sound effect prompt.")
            } else {
                let text = try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .newlines)
                guard text.utf16.count <= 4100 else { throw MusicError.validation("The prompt exceeds the 4100-character Music limit.") }
                if isSoundEffect && text.utf16.count > GenerationRequest.soundEffectsPromptLimit {
                    soundEffectPrompt = prompt
                    longMusicPrompt = text
                    skipNextModelDraftCapture = true
                    preferences.model = MusicModel.v25.rawValue
                }
                prompt = text
                filename.openedDocument(named: url.deletingPathExtension().lastPathComponent)
                promptDocument = url
            }
            addStatus("Opened \(url.lastPathComponent).")
        } catch { show(error) }
    }

    func savePrompt(as newFile: Bool = false) {
        if !newFile, let promptDocument {
            do {
                try Data((prompt + "\n").utf8).write(to: promptDocument, options: .atomic)
                addStatus("Saved \(promptDocument.lastPathComponent).")
            } catch { show(error) }
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = GenerationRequest.safeStem(baseName.isEmpty ? prompt : baseName) + ".txt"
        panel.directoryURL = outputURL
        do { try FileManager.default.createDirectory(at: outputURL, withIntermediateDirectories: true) }
        catch { show(error); return }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try Data((prompt + "\n").utf8).write(to: url, options: .atomic)
            promptDocument = url
            addStatus("Saved \(url.lastPathComponent).")
        } catch { show(error) }
    }

    func openPlan() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try importPlan(url)
            addStatus("Opened \(url.lastPathComponent).")
        } catch { show(error) }
    }

    private func importPlan(_ url: URL) throws {
        let imported = try CompositionPlan.decodePayload(Data(contentsOf: url))
        if isSoundEffect {
            soundEffectPrompt = prompt
            skipNextModelDraftCapture = true
            preferences.model = MusicModel.v25.rawValue
            prompt = longMusicPrompt ?? ""
        }
        promptDocument = nil
        plan = imported
        planEnabled = true
        showPlanEditor = true
    }

    func editPlan() {
        guard !isBusy else { return }
        guard selectedModel == .v2 || selectedModel == .v25 else {
            show(MusicError.validation("Composition plans require Music v2 or v2.5."))
            return
        }
        showPlanEditor = true
    }

    func exportPlan() {
        guard let plan else { show(MusicError.validation("Create a composition plan first.")); return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = GenerationRequest.safeStem(baseName.isEmpty ? prompt : baseName) + ".plan.json"
        panel.directoryURL = outputURL
        do { try FileManager.default.createDirectory(at: outputURL, withIntermediateDirectories: true) }
        catch { show(error); return }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try plan.encodedPayload().write(to: url, options: .atomic)
            addStatus("Exported \(url.lastPathComponent).")
        } catch { show(error) }
    }

    func suggestPlan() {
        guard !isBusy else { return }
        let clean = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 4100 else { show(MusicError.validation("Enter a prompt of no more than 4,100 characters.")); return }
        guard selectedModel == .v2 || selectedModel == .v25 else { show(MusicError.validation("Choose Music v2 or v2.5 for a plan.")); return }
        isBusy = true
        addStatus("Requesting a composition plan.")
        Task {
            defer { isBusy = false }
            do {
                guard let key = try KeychainStore.read(), !key.isEmpty else { throw MusicError.validation("Add an API key in Settings first.") }
                plan = try await service.suggestPlan(prompt: clean, seconds: preferences.durationSeconds, model: selectedModel, key: key)
                planEnabled = true
                showPlanEditor = true
                addStatus("Composition plan received. Review its sections before generation.")
            } catch { show(error) }
        }
    }

    func prepareGeneration() {
        guard !isBusy else { return }
        do {
            var request = GenerationRequest(prompt: prompt, baseName: baseName, outputFolder: outputURL,
                durationSeconds: preferences.durationSeconds, variations: preferences.variations,
                instrumental: preferences.instrumental, model: selectedModel, format: selectedFormat,
                includeDetails: !isSoundEffect && preferences.includeDetails, plan: usesPlan ? plan : nil, effects: preferences.effects)
            request.useGeneratedTitle = !isSoundEffect && baseName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if usesPlan && plan == nil { throw MusicError.validation("Create or open a composition plan first.") }
            let indices = try BatchPlanner.pending(request)
            guard !indices.isEmpty else {
                addStatus("All requested variations already exist. Nothing to generate.")
                notice = AppNotice(title: "Already Complete", message: "All requested tracks already exist. No new request was sent to ElevenLabs.")
                return
            }
            pendingRequest = request
            pendingIndices = indices
            showConfirmation = true
        } catch { show(error) }
    }

    var confirmationText: String {
        guard let request = pendingRequest else { return "" }
        let existing = request.variations - pendingIndices.count
        let kept = existing > 0 ? "\n\(existing) completed \(existing == 1 ? "variation" : "variations") will be kept unchanged." : ""
        let modelWarning = existing > 0 && !request.isSoundEffect ? "\nExisting tracks may use a different model. Only continue if you want to add tracks from the selected model to this batch." : ""
        return request.confirmationIntro(pendingCount: pendingIndices.count) + "\nModel: \(request.model.title)\nFormat: \(request.format.title)" + kept + modelWarning + "\nElevenLabs credits may be charged for each new request."
    }

    func playSelected() { if let selectedOutput { play([selectedOutput]) } }
    func stopPlayback() { playback.stop() }
    func acceptSoundtrack(_ urls: [URL]) {
        completed.append(contentsOf: urls)
        if completed.count > 200 { completed.removeFirst(completed.count - 200) }
        selectedOutput = urls.first
        addStatus("Video soundtrack complete. Saved \(urls.count) recordings.")
        if preferences.autoPlayGenerations == true { play(urls) }
        else if preferences.completionSound == true { NSSound.beep() }
        if let app = NSApp { NSAccessibility.post(element: app.mainWindow ?? app, notification: .announcementRequested,
            userInfo: [.announcement: "Soundtrack generation complete", .priority: NSAccessibilityPriorityLevel.high.rawValue]) }
    }
    private func play(_ urls: [URL]) {
        playback.onError = { [weak self] message in self?.show(MusicError.response(message)) }
        playback.playSequence(urls, device: preferences.playbackDevice ?? "")
    }
    func shutdown() { stopPlayback(); ContextHelp.shared.stop(); flushDrafts() }
    func beginGeneration() {
        guard let request = pendingRequest, !pendingIndices.isEmpty else { return }
        isBusy = true
        stopPlayback()
        completed = []
        let indices = pendingIndices
        generationTask = Task {
            defer { isBusy = false; generationTask = nil; pendingRequest = nil; pendingIndices = []; checkBalance() }
            do {
                guard let key = try KeychainStore.read(), !key.isEmpty else { throw MusicError.validation("Add an API key in Settings first.") }
                var reportedCredits: [Decimal?] = []
                for index in indices {
                    try Task.checkCancellation()
                    addStatus("Generating variation \(index) of \(request.variations).")
                    let result = try await service.generate(request, index: index, key: key)
                    reportedCredits.append(result.reportedCredits)
                    completed.append(result.url)
                    selectedOutput = result.url
                    addStatus("Saved \(result.url.lastPathComponent). Generation time: \(String(format: "%.1f", result.seconds)) seconds.")
                }
                let summary = "Generation complete. \(completed.count) new track(s) saved to \(request.outputFolder.path)."
                addStatus(summary)
                if let credits = RunCreditUsage.completionLine(reportedCredits) { addStatus(credits) }
                if preferences.completionSound == true && preferences.autoPlayGenerations != true { NSSound.beep() }
                if let app = NSApp { NSAccessibility.post(element: app.mainWindow ?? app, notification: .announcementRequested, userInfo: [.announcement: "Generation complete", .priority: NSAccessibilityPriorityLevel.high.rawValue]) }
                if preferences.autoPlayGenerations == true { play(completed) }
            } catch is CancellationError {
                addStatus("Generation cancelled. Completed tracks were kept.")
            } catch {
                show(error)
                addStatus("Generation stopped. Completed tracks were kept.")
            }
        }
    }

    func cancelGeneration() { generationTask?.cancel() }

    func openOutputFolder() {
        do {
            try FileManager.default.createDirectory(at: outputURL, withIntermediateDirectories: true)
            NSWorkspace.shared.open(outputURL)
        } catch { show(error) }
    }

    func openManual() {
        guard let url = Bundle.main.url(forResource: "Manual", withExtension: "html") else {
            show(MusicError.response("The Mac manual is missing from this build.")); return
        }
        NSWorkspace.shared.open(url)
    }

    func openProjectPage() {
        let url = URL(string: "https://github.com/OnjLouis/ElevenLabsMusicGenerator")!
        if !NSWorkspace.shared.open(url) {
            show(MusicError.response("Could not open the project page in your browser."))
        }
    }

    func openDonatePage() {
        let url = URL(string: "https://onj.me/donate")!
        if !NSWorkspace.shared.open(url) {
            show(MusicError.response("Could not open the donation page in your browser."))
        }
    }

    func openUsageAnalytics() {
        let url = URL(string: "https://elevenlabs.io/app/developers/analytics/usage")!
        if !NSWorkspace.shared.open(url) {
            show(MusicError.response("Could not open ElevenLabs Usage Analytics in your browser."))
        }
    }

    func checkBalance() {
        guard !checkingBalance else { balanceRefreshPending = true; return }
        checkingBalance = true
        balanceText = "Checking ElevenLabs subscription balance..."
        Task {
            defer {
                checkingBalance = false
                if balanceRefreshPending {
                    balanceRefreshPending = false
                    checkBalance()
                }
            }
            do {
                guard let key = try KeychainStore.read(), !key.isEmpty else {
                    throw MusicError.validation("Save an ElevenLabs API key in Settings before checking the balance.")
                }
                let balance = try await MusicService().subscriptionBalance(key)
                balanceText = balance.display()
            } catch {
                balanceText = "Could not check the subscription balance: \(error.localizedDescription)\nA restricted API key may not permit subscription access. Generation is unaffected."
            }
        }
    }

    func focusBalance() { balanceFocusRequest += 1 }
    func focusStatus() { statusFocusRequest += 1 }

    func checkUpdatesOnLaunch() {
        guard !checkedUpdatesOnLaunch, preferences.autoUpdateOnLaunch != false else { return }
        checkedUpdatesOnLaunch = true
        checkUpdates(automatic: true)
    }

    func checkUpdates(automatic: Bool = false) {
        guard !checkingUpdates else { return }
        checkingUpdates = true
        Task {
            defer { checkingUpdates = false }
            do {
                let url = URL(string: "https://api.github.com/repos/OnjLouis/ElevenLabsMusicGenerator/releases?per_page=100")!
                var request = URLRequest(url: url)
                request.setValue("ElevenLabs Music Generator updater", forHTTPHeaderField: "User-Agent")
                request.timeoutInterval = 20
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw MusicError.response("The release server did not respond.")
                }
                if http.statusCode == 404 {
                    if !automatic { notice = AppNotice(title: "Check for Updates", message: "No published release channel is available yet.") }
                    return
                }
                guard http.statusCode == 200 else {
                    throw MusicError.response("The release check returned HTTP \(http.statusCode).")
                }
                guard let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else {
                    throw MusicError.response("The app version could not be read.")
                }
                guard let release = try ReleaseCatalog.newerMacRelease(in: data, currentVersion: current) else {
                    if !automatic { notice = AppNotice(title: "Check for Updates", message: "ElevenLabs Music Generator \(current) is up to date.") }
                    return
                }
                if automatic && preferences.installUpdatesSilently == true {
                    addStatus("Installing verified update \(release.version).")
                    try await MacUpdateInstaller.start(release)
                    return
                }
                let alert = NSAlert()
                alert.messageText = "Version \(release.version) is available"
                alert.informativeText = "Download and install the signed Mac update, then relaunch the app?"
                alert.addButton(withTitle: "Install")
                alert.addButton(withTitle: "Version History")
                alert.addButton(withTitle: "Later")
                switch alert.runModal() {
                case .alertFirstButtonReturn:
                    addStatus("Installing verified update \(release.version).")
                    try await MacUpdateInstaller.start(release)
                case .alertSecondButtonReturn:
                    if !NSWorkspace.shared.open(release.page) {
                        throw MusicError.response("Could not open version history in your browser.")
                    }
                default:
                    break
                }
            } catch {
                if automatic { addStatus("Automatic update check could not finish: \(error.localizedDescription)") }
                else { show(error) }
            }
        }
    }

    func show(_ error: Error) {
        let message = error.localizedDescription
        notice = AppNotice(title: "ElevenLabs Music Generator", message: message)
        addStatus("Error: \(message)")
    }
}
