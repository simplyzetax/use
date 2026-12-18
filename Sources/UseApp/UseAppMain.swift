import ActionDSL
import AppKit
import AVFoundation
import Speech
import CaptureCore
import Carbon
import CerebrasEngine
import Foundation
import InputCore
import MemoryStore
import OverlayUI
import SwiftUI
import VoiceCore

@main
@MainActor
struct UseAppLauncher {
    private static let sharedDelegate = UseAppDelegate()

    static func main() {
        // Launch with open -n -W --stdout FILE /Applications/Use.app --args --check-permissions
        // so macOS evaluates Use itself, without opening a session or requesting permission.
        if CommandLine.arguments.dropFirst() == ["--check-permissions"] {
            print("Screen recording granted: \(ScreenCaptureManager.hasScreenRecordingPermission())")
            print("Accessibility granted: \(DesktopExecutor.hasAccessibilityPermission(prompt: false))")
            print("Microphone granted: \(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)")
            print("Speech recognition granted: \(SFSpeechRecognizer.authorizationStatus() == .authorized)")
            return
        }
        let app = NSApplication.shared
        app.delegate = sharedDelegate
        app.setActivationPolicy(.accessory) // Menu bar + floating Liquid Glass panel (no Dock clutter)
        app.run()
    }
}

@MainActor
final class UseAppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var composerPanel: NSPanel?
    private var settingsWindow: NSWindow?
    private var columnWindow: NSWindow?
    private var fillWindow: NSWindow?
    private var skillsWindow: NSWindow?
    private let fill = AutofillModel()
    private var hotKey: GlobalHotKey?
    private var voiceHotKey: GlobalHotKey?
    private var activeAppObserver: NSObjectProtocol?

    private let composerModel = ComposerViewModel()
    private let voiceController = VoiceController()
    private let overlayController = ScreenOverlayController()
    private var coordinator: AgentCoordinator?

    private let defaults = UserDefaults.standard

    func applicationDidFinishLaunching(_ notification: Notification) {
        let config = loadConfiguration()
        voiceController.transcriptionConfig = loadVoiceConfiguration()
        composerModel.speedTier = config.speedTier
        composerModel.showTimingHUD = defaults.object(forKey: "use.showTimingHUD") as? Bool ?? true

        do {
            coordinator = try AgentCoordinator(
                engineConfig: config,
                composerModel: composerModel,
                overlayController: overlayController,
                voice: voiceController
            )
            coordinator?.autoLearnEnabled = defaults.object(forKey: "use.autoLearn") as? Bool ?? true
        } catch {
            composerModel.errorBanner = "Memory store init failed: \(error.localizedDescription)"
        }

        wireComposerCallbacks()
        observeFrontmostAppChanges()
        setupMainMenu()
        setupMenuBar()
        setupGlobalHotKey()
        showComposer(focus: true)
    }

    /// Tracks every frontmost app switch live so clicking directly into Use's floating composer
    /// NEVER restores a stale previous app (e.g. T3 Code) over the window you are actually working in!
    private func observeFrontmostAppChanges() {
        coordinator?.rememberTargetApp(NSWorkspace.shared.frontmostApplication)
        activeAppObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor [weak self] in
                self?.coordinator?.rememberTargetApp(app)
            }
        }
    }

    /// Standard macOS Edit/App/Window mainMenu so Cmd+V/C/X/A/Z/W/Q work in all text fields & Settings.
    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Settings…", action: #selector(menuOpenSettings), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Use", action: #selector(menuQuit), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }

    private func wireComposerCallbacks() {
        composerModel.onColumn = { [weak self] task in self?.showColumn(task) }
        composerModel.onAutofill = { [weak self] in self?.showAutofill() }
        composerModel.onSkills = { [weak self] in self?.showSkills() }
        composerModel.onSubmitPrompt = { [weak self] prompt in
            self?.coordinator?.submitPromptOrSteer(prompt)
        }
        composerModel.onStop = { [weak self] in
            self?.coordinator?.stopSession(reason: "Stopped")
        }
        composerModel.onToggleVoice = { [weak self] in
            guard let self else { return }
            Task { await self.voiceController.toggleListening() }
        }
        composerModel.onOpenSettings = { [weak self] in
            self?.openSettings()
        }
        composerModel.onChangeSpeedTier = { [weak self] tier in
            guard let self else { return }
            self.defaults.set(tier.rawValue, forKey: "use.speedTier")
            let updated = self.loadConfiguration()
            self.coordinator?.updateConfiguration(updated, showTimingHUD: self.composerModel.showTimingHUD)
        }
        composerModel.onClearDrawings = { [weak self] in
            guard let self else { return }
            self.overlayController.model.clearDrawings()
            self.composerModel.drawingCount = 0
            self.overlayController.hideOverlayIfEmpty()
        }
        composerModel.onDismissComposer = { [weak self] in
            guard let self else { return }
            if self.composerModel.isRunning {
                self.coordinator?.stopSession(reason: "Stopped")
            }
            self.composerModel.responseText = nil
            self.composerPanel?.orderOut(nil)
        }
        composerModel.onReviewLatestTrace = { [weak self] in
            self?.openSettings(reviewLatest: true)
        }
        composerModel.onExportLatestTrace = { [weak self] in
            self?.exportLatestTraceQuick()
        }
        composerModel.onDesiredHeightChanged = { [weak self] desiredHeight in
            self?.resizeComposerPanel(toHeight: desiredHeight)
        }
    }

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let btn = item.button {
            btn.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Use")
        }
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Toggle Use (Ctrl+Space)", action: #selector(menuToggleComposer), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Toggle Live Voice (Ctrl+Shift+Space)", action: #selector(menuToggleVoice), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Autofill files…", action: #selector(showAutofill), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Learned skills…", action: #selector(showSkills), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Clear On-Screen Drawings", action: #selector(menuClearDrawings), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Export Last Session Trace…", action: #selector(menuExportLastTrace), keyEquivalent: "e"))
        menu.addItem(NSMenuItem(title: "Export All Recent Traces…", action: #selector(menuExportAllTraces), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Open Debug Traces Folder", action: #selector(menuOpenTracesFolder), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Settings & Permissions…", action: #selector(menuOpenSettings), keyEquivalent: ","))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit Use", action: #selector(menuQuit), keyEquivalent: "q"))
        item.menu = menu
        statusItem = item
    }

    private func setupGlobalHotKey() {
        // Control + Space (matching Skydive!)
        hotKey = GlobalHotKey { [weak self] in
            Task { @MainActor [weak self] in
                self?.toggleComposer()
            }
        }
        // Control + Shift + Space: instant hands-free Live Voice Mode from any app!
        voiceHotKey = GlobalHotKey(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey | shiftKey)) { [weak self] in
            Task { @MainActor [weak self] in
                self?.toggleLiveVoiceFromAnywhere()
            }
        }
    }

    @objc private func menuToggleVoice() {
        toggleLiveVoiceFromAnywhere()
    }

    private func toggleLiveVoiceFromAnywhere() {
        if !voiceController.isListening {
            showComposer(focus: false)
        }
        Task { await voiceController.toggleListening() }
    }

    private func toolWindow<V: View>(_ title: String, _ view: V, previous: NSWindow?) -> NSWindow {
        let window = previous ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 730, height: 525),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        if previous == nil { window.center() }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        return window
    }

    private func showColumn(_ instruction: String) {
        guard let coordinator, !composerModel.isRunning, let app = coordinator.activeTargetApp() else { return }
        let graph = coordinator.axSnapshotter
        composerModel.statusText = "Finding visible rows..."
        Task { [weak self] in
            guard let self else { return }
            do {
                async let capture = coordinator.capture.captureFrame()
                let snap = await Task.detached { graph.captureSnapshot(for: app, raw: true) }.value
                let frame = try await capture
                let bounds = frame.transform.primaryRegion.desktopBounds
                let rows = snap.root?.columnCandidates(in: bounds) ?? []
                guard !snap.isSecureInputActive, !rows.isEmpty else {
                    composerModel.statusText = "No readable rows in this window"
                    return
                }
                composerModel.statusText = "Select rows to fill"
                let view = ScreenColumn(rows: rows, instruction: instruction, config: coordinator.engine.configuration) { [weak self] selected in
                    guard let self, !self.composerModel.isRunning else { return }
                    self.columnWindow?.orderOut(nil)
                    app.activate()
                    coordinator.overlayController.model.activeTransform = frame.transform
                    var count = 0
                    for (row, value) in selected {
                        if let live = graph.liveNode(row.id, pid: app.processIdentifier), live.label == row.label,
                           coordinator.runtime.attach(live, pid: app.processIdentifier, text: value) { count += 1 }
                    }
                    self.composerModel.drawingCount = self.overlayController.logicalDrawingGroupCount
                    self.composerModel.statusText = "Pinned \(count) of \(selected.count) - stale rows skipped"
                }
                self.columnWindow = self.toolWindow("Use - Screen Autofill - \(snap.appName)", view, previous: self.columnWindow)
            } catch { composerModel.errorBanner = error.localizedDescription }
        }
    }

    @objc private func showAutofill() {
        guard let coordinator else { return }
        fillWindow = toolWindow("Use · Autofill", AutofillView(model: fill, library: coordinator.library,
            learn: coordinator.autoLearnEnabled), previous: fillWindow)
    }

    @objc private func showSkills() {
        guard let coordinator else { return }
        let view = SkillsView(library: coordinator.library, run: { [weak self] skill in
            self?.skillsWindow?.orderOut(nil)
            self?.showComposer(focus: false)
            self?.coordinator?.review(skill)
        })
        skillsWindow = toolWindow("Use · Learned skills", view, previous: skillsWindow)
    }

    @objc private func menuToggleComposer() { toggleComposer() }
    @objc private func menuClearDrawings() {
        overlayController.model.clearDrawings()
        composerModel.drawingCount = 0
        overlayController.hideOverlayIfEmpty()
    }
    @objc private func menuOpenSettings() { openSettings() }
    @objc private func menuExportLastTrace() { exportLatestTraceWithDialog() }
    @objc private func menuExportAllTraces() { exportAllTracesWithDialog() }
    @objc private func menuOpenTracesFolder() {
        guard let root = coordinator?.traceRecorder.tracesRootURL else { return }
        NSWorkspace.shared.open(root)
    }

    /// 1-click export from the composer card / error banner: copies `report.md` path to clipboard & reveals bundle in Finder.
    private func exportLatestTraceQuick() {
        guard let dir = coordinator?.traceRecorder.latestSessionDirectoryURL() else {
            composerModel.statusText = "No session trace recorded yet"
            return
        }
        let reportURL = dir.appendingPathComponent("report.md")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(reportURL.path, forType: .string)
        NSWorkspace.shared.activateFileViewerSelecting([reportURL])
        composerModel.statusText = "Trace path copied · revealed in Finder"
    }

    private func exportLatestTraceWithDialog() {
        guard let dir = coordinator?.traceRecorder.latestSessionDirectoryURL() else {
            composerModel.statusText = "No session trace recorded yet"
            return
        }
        exportTraceDirectoryWithDialog(dir)
    }

    private func exportTraceDirectoryWithDialog(_ sourceDir: URL) {
        guard let recorder = coordinator?.traceRecorder else { return }
        let panel = NSSavePanel()
        panel.title = "Export Use Debug Trace"
        panel.prompt = "Export Folder"
        panel.nameFieldStringValue = "Use-Trace-\(sourceDir.lastPathComponent)"
        panel.canCreateDirectories = true
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let dest = panel.url {
            do {
                let exported = try recorder.exportSession(from: sourceDir, to: dest)
                let reportPath = exported.appendingPathComponent("report.md").path
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(reportPath, forType: .string)
                NSWorkspace.shared.activateFileViewerSelecting([exported.appendingPathComponent("report.md")])
                composerModel.statusText = "Exported trace & copied report.md path"
            } catch {
                composerModel.errorBanner = "Export failed: \(error.localizedDescription)"
            }
        }
    }

    private func exportAllTracesWithDialog() {
        guard let recorder = coordinator?.traceRecorder else { return }
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let panel = NSSavePanel()
        panel.title = "Export Recent Use Threads"
        panel.prompt = "Export Bundle"
        panel.nameFieldStringValue = "Use-All-Traces-\(fmt.string(from: Date()))"
        panel.canCreateDirectories = true
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let dest = panel.url {
            do {
                let exported = try recorder.exportRecentBundle(limit: 15, to: dest)
                let indexPath = exported.appendingPathComponent("all-threads-report.md").path
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(indexPath, forType: .string)
                NSWorkspace.shared.activateFileViewerSelecting([exported.appendingPathComponent("all-threads-report.md")])
                composerModel.statusText = "Exported all recent traces & copied path"
            } catch {
                composerModel.errorBanner = "Export failed: \(error.localizedDescription)"
            }
        }
    }
    @objc private func menuQuit() {
        coordinator?.research.stop()
        coordinator?.stopSession()
        NSApp.terminate(nil)
    }

    private func toggleComposer() {
        if let panel = composerPanel, panel.isVisible {
            panel.orderOut(nil)
        } else {
            showComposer(focus: true)
        }
    }

    private func showComposer(focus: Bool) {
        // Remember which app the user was working in BEFORE our composer steals focus!
        coordinator?.rememberTargetApp(NSWorkspace.shared.frontmostApplication)
        coordinator?.prepareOnComposerOpen()

        // Anchor tightly on the display where the user's cursor currently is, 12pt below menu bar (matching Skydive!)
        let mouseLoc = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouseLoc) }) ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let panelWidth: CGFloat = 576
        let initialHeight: CGFloat = 78
        let originX = visible.midX - panelWidth / 2
        let originY = visible.maxY - initialHeight - 12
        let frame = NSRect(x: originX, y: originY, width: panelWidth, height: initialHeight)

        if composerPanel == nil {
            let panel = FloatingKeyPanel(
                contentRect: frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.isReleasedWhenClosed = false
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.level = .floating
            panel.isMovableByWindowBackground = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.onEscape = { [weak self] in
                guard let self else { return }
                if !self.composerModel.isRunning {
                    self.composerModel.responseText = nil
                    self.composerPanel?.orderOut(nil)
                }
            }
            panel.contentView = NSHostingView(rootView: FloatingComposerView(viewModel: composerModel, voice: voiceController))
            composerPanel = panel
            coordinator?.executor.composerPanel = panel
        } else {
            let curH = composerPanel?.frame.height ?? initialHeight
            composerPanel?.setFrame(NSRect(x: originX, y: visible.maxY - curH - 12, width: panelWidth, height: curH), display: true)
        }

        if focus {
            NSApp.activate(ignoringOtherApps: true)
            composerPanel?.makeKeyAndOrderFront(nil)
        } else {
            composerPanel?.orderFrontRegardless()
        }
    }

    /// Keeps the top edge pinned (12pt below menu bar or wherever the user dragged it) while growing/shrinking tightly to SwiftUI content — zero dead click-blocking region!
    private func resizeComposerPanel(toHeight desiredHeight: CGFloat) {
        guard let panel = composerPanel else { return }
        let clampedH = max(76, min(520, ceil(desiredHeight) + 12))
        guard abs(panel.frame.height - clampedH) > 1.0 else { return }
        let topEdge = panel.frame.maxY
        let newFrame = NSRect(x: panel.frame.minX, y: topEdge - clampedH, width: panel.frame.width, height: clampedH)
        panel.setFrame(newFrame, display: true, animate: false)
    }

    private func openSettings(reviewLatest: Bool = false) {
        let cfg = loadConfiguration()
        let autoLearn = defaults.object(forKey: "use.autoLearn") as? Bool ?? true
        var payload = SettingsPayload(
            provider: cfg.provider,
            cerebrasApiKey: defaults.string(forKey: "use.cerebrasApiKey") ?? "",
            openRouterApiKey: defaults.string(forKey: "use.openRouterApiKey") ?? "",
            customApiKey: defaults.string(forKey: "use.customApiKey") ?? "",
            cerebrasModel: defaults.string(forKey: "use.cerebrasModel") ?? ProviderPreset.cerebras.defaultModel,
            openRouterModel: defaults.string(forKey: "use.openRouterModel") ?? ProviderPreset.openRouter.defaultModel,
            customModel: defaults.string(forKey: "use.customModel") ?? ProviderPreset.custom.defaultModel,
            customEndpointURLString: defaults.string(forKey: "use.customEndpointURL") ?? ProviderPreset.custom.defaultEndpointURL.absoluteString,
            openRouterRouting: defaults.string(forKey: "use.openRouterRouting").flatMap(OpenRouterProviderRouting.init(rawValue:)) ?? .autoLatency,
            openRouterCustomProvider: defaults.string(forKey: "use.openRouterCustomProvider") ?? "",
            speedTier: cfg.speedTier,
            showTimingHUD: composerModel.showTimingHUD,
            autoLearnEnabled: autoLearn,
            customInstructions: cfg.customInstructions,
            learnedNotes: coordinator?.memoryStore.listAllNotes() ?? [],
            recentTraces: coordinator?.traceRecorder.listRecentTraces(limit: 15) ?? [],
            recordedSessionCount: coordinator?.memoryStore.historyCount() ?? 0,
            screenPermissionGranted: ScreenCaptureManager.hasScreenRecordingPermission(),
            accessibilityPermissionGranted: DesktopExecutor.hasAccessibilityPermission(prompt: false)
        )

        payload.codexModel = subscriptionModel(.codex)
        payload.claudeModel = subscriptionModel(.claude)
        // Keep HTTP preferences when a subscription is selected.
        payload.automaticRouting = defaults.object(forKey: "use.automaticRouting") as? Bool ?? true
        payload.lookahead = defaults.object(forKey: "use.lookahead") as? Bool ?? true
        payload.clefReflexEnabled = defaults.object(forKey: "use.clefReflexEnabled") as? Bool ?? true
        payload.recoveryModel = defaults.string(forKey: "use.recoveryModel") ?? cfg.recoveryModel
        payload.desktopProtocol = defaults.string(forKey: "use.desktopProtocol").flatMap(DesktopProtocol.init(rawValue:)) ?? .automatic
        let voiceCfg = loadVoiceConfiguration()
        payload.voiceEngineMode = voiceCfg.mode
        payload.voiceTranscriptionModel = voiceCfg.model
        payload.voiceLanguage = voiceCfg.language
        let view = SettingsSheetView(
            payload: payload,
            reviewLatest: reviewLatest,
            onSave: { [weak self] newPayload in
                guard let self else { return }
                self.defaults.set(newPayload.provider.rawValue, forKey: "use.provider")
                self.defaults.set(newPayload.cerebrasApiKey, forKey: "use.cerebrasApiKey")
                self.defaults.set(newPayload.openRouterApiKey, forKey: "use.openRouterApiKey")
                self.defaults.set(newPayload.customApiKey, forKey: "use.customApiKey")
                self.defaults.set(newPayload.cerebrasModel, forKey: "use.cerebrasModel")
                self.defaults.set(newPayload.openRouterModel, forKey: "use.openRouterModel")
                self.defaults.set(newPayload.codexModel, forKey: "use.codexModel")
                self.defaults.set(newPayload.claudeModel, forKey: "use.claudeModel")
                self.defaults.set(newPayload.customModel, forKey: "use.customModel")
                self.defaults.set(newPayload.customEndpointURLString, forKey: "use.customEndpointURL")
                self.defaults.set(newPayload.openRouterRouting.rawValue, forKey: "use.openRouterRouting")
                self.defaults.set(newPayload.openRouterCustomProvider, forKey: "use.openRouterCustomProvider")
                self.defaults.set(newPayload.automaticRouting, forKey: "use.automaticRouting")
                self.defaults.set(newPayload.lookahead, forKey: "use.lookahead")
                self.defaults.set(newPayload.clefReflexEnabled, forKey: "use.clefReflexEnabled")
                self.defaults.set(newPayload.recoveryModel, forKey: "use.recoveryModel")
                self.defaults.set(newPayload.desktopProtocol.rawValue, forKey: "use.desktopProtocol")
                self.defaults.set(newPayload.speedTier.rawValue, forKey: "use.speedTier")
                self.defaults.set(newPayload.voiceEngineMode.rawValue, forKey: "use.voiceEngineMode")
                self.defaults.set(newPayload.voiceTranscriptionModel, forKey: "use.voiceTranscriptionModel")
                self.defaults.set(newPayload.voiceLanguage.rawValue, forKey: "use.voiceLanguage")
                self.defaults.set(newPayload.showTimingHUD, forKey: "use.showTimingHUD")
                self.defaults.set(newPayload.autoLearnEnabled, forKey: "use.autoLearn")
                self.defaults.set(newPayload.customInstructions, forKey: "use.customInstructions")
                let updated = self.loadConfiguration()
                self.voiceController.transcriptionConfig = self.loadVoiceConfiguration()
                self.coordinator?.updateConfiguration(updated, showTimingHUD: newPayload.showTimingHUD, autoLearnEnabled: newPayload.autoLearnEnabled)
                self.composerModel.statusText = "Ready · \(updated.provider.displayName) (\(updated.model))"
            },
            onRequestScreenPermission: {
                _ = ScreenCaptureManager.requestScreenRecordingPermission()
            },
            onRequestAccessibilityPermission: {
                _ = DesktopExecutor.hasAccessibilityPermission(prompt: true)
            },
            onSaveMemoryNote: { [weak self] path, content in
                self?.coordinator?.memoryStore.writeNote(path: path, content: content)
            },
            onDeleteMemoryNote: { [weak self] path in
                self?.coordinator?.memoryStore.deleteNote(path: path)
            },
            onResetMemory: { [weak self] in
                self?.coordinator?.memoryStore.resetAllMemory()
                self?.coordinator?.library.clear()
                self?.composerModel.suggestion = nil
            },
            onExportTrace: { [weak self] summary in
                self?.exportTraceDirectoryWithDialog(summary.directoryURL)
            },
            onExportAllTraces: { [weak self] in
                self?.exportAllTracesWithDialog()
            },
            onOpenTracesFolder: { [weak self] in
                guard let root = self?.coordinator?.traceRecorder.tracesRootURL else { return }
                NSWorkspace.shared.open(root)
            },
            onClose: { [weak self] in
                self?.settingsWindow?.orderOut(nil)
                self?.settingsWindow = nil
            }
        )

        settingsWindow?.orderOut(nil)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 850, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        win.title = "Use Settings"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.titlebarSeparatorStyle = .none
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        win.contentView = host
        win.contentMinSize = NSSize(width: 710, height: 480)
        win.center()
        win.setFrameAutosaveName("UsePreferences")
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        settingsWindow = win
    }

    private func subscriptionModel(_ cli: SubscriptionCLI) -> String {
        if let model = defaults.string(forKey: "use.\(cli.rawValue)Model"), cli.models.contains(model) {
            return model
        }
        return cli.models[0]
    }

    private func loadConfiguration() -> EngineConfiguration {
        let env = ProcessInfo.processInfo.environment
        let savedProvider = defaults.string(forKey: "use.provider").flatMap(ProviderPreset.init(rawValue:))

        // Smart default: if no provider saved yet and OPENROUTER_API_KEY is set (without CEREBRAS_API_KEY), use OpenRouter
        let provider: ProviderPreset
        if let savedProvider {
            provider = savedProvider
        } else if (env["CEREBRAS_API_KEY"] ?? "").isEmpty, !(env["OPENROUTER_API_KEY"] ?? "").isEmpty {
            provider = .openRouter
        } else {
            provider = .cerebras
        }

        let apiKey: String
        let model: String
        let endpointURL: URL

        switch provider {
        case .codex, .claude:
            apiKey = ""
            model = subscriptionModel(provider == .codex ? .codex : .claude)
            endpointURL = provider.defaultEndpointURL
        case .cerebras:
            let saved = defaults.string(forKey: "use.cerebrasApiKey") ?? ""
            apiKey = saved.isEmpty ? (env["CEREBRAS_API_KEY"] ?? "") : saved
            model = defaults.string(forKey: "use.cerebrasModel") ?? ProviderPreset.cerebras.defaultModel
            endpointURL = ProviderPreset.cerebras.defaultEndpointURL
        case .openRouter:
            let saved = defaults.string(forKey: "use.openRouterApiKey") ?? ""
            apiKey = saved.isEmpty ? (env["OPENROUTER_API_KEY"] ?? "") : saved
            model = defaults.string(forKey: "use.openRouterModel") ?? ProviderPreset.openRouter.defaultModel
            endpointURL = ProviderPreset.openRouter.defaultEndpointURL
        case .custom:
            let saved = defaults.string(forKey: "use.customApiKey") ?? ""
            apiKey = saved.isEmpty ? (env["OPENAI_API_KEY"] ?? "") : saved
            model = defaults.string(forKey: "use.customModel") ?? ProviderPreset.custom.defaultModel
            let epStr = defaults.string(forKey: "use.customEndpointURL") ?? ProviderPreset.custom.defaultEndpointURL.absoluteString
            endpointURL = URL(string: epStr) ?? ProviderPreset.custom.defaultEndpointURL
        }

        let tierRaw = defaults.string(forKey: "use.speedTier") ?? SpeedTier.fastest.rawValue
        let speedTier = SpeedTier(rawValue: tierRaw) ?? .fastest
        let custom = defaults.string(forKey: "use.customInstructions") ?? ""
        let orRouting = defaults.string(forKey: "use.openRouterRouting").flatMap(OpenRouterProviderRouting.init(rawValue:)) ?? .autoLatency
        let orCustomProv = defaults.string(forKey: "use.openRouterCustomProvider") ?? ""

        var result = EngineConfiguration(
            provider: provider,
            endpointURL: endpointURL,
            apiKey: apiKey,
            model: model,
            speedTier: speedTier,
            customInstructions: custom,
            openRouterRouting: orRouting,
            openRouterCustomProvider: orCustomProv
        )
        if provider.subscription != nil { return result }
        result.automaticRouting = defaults.object(forKey: "use.automaticRouting") as? Bool ?? true
        result.lookahead = defaults.object(forKey: "use.lookahead") as? Bool ?? true
        result.clefReflexEnabled = defaults.object(forKey: "use.clefReflexEnabled") as? Bool ?? true
        let savedOR = defaults.string(forKey: "use.openRouterApiKey") ?? ""
        result.clefOpenRouterApiKey = savedOR.isEmpty ? (env["OPENROUTER_API_KEY"] ?? "") : savedOR
        result.recoveryModel = defaults.string(forKey: "use.recoveryModel") ?? result.recoveryModel
        result.desktopProtocol = defaults.string(forKey: "use.desktopProtocol").flatMap(DesktopProtocol.init(rawValue:)) ?? .automatic
        return result
    }

    private func loadVoiceConfiguration() -> VoiceTranscriptionConfig {
        let env = ProcessInfo.processInfo.environment
        let savedKey = defaults.string(forKey: "use.openRouterApiKey") ?? ""
        let key = savedKey.isEmpty ? (env["OPENROUTER_API_KEY"] ?? "") : savedKey
        let mode = defaults.string(forKey: "use.voiceEngineMode").flatMap(VoiceEngineMode.init(rawValue:)) ?? .hybridOpenRouter
        let model = defaults.string(forKey: "use.voiceTranscriptionModel") ?? VoiceTranscriptionConfig.defaultModel
        let language = defaults.string(forKey: "use.voiceLanguage").flatMap(VoiceLanguage.init(rawValue:)) ?? .auto
        return VoiceTranscriptionConfig(mode: mode, model: model, language: language, openRouterApiKey: key)
    }
}

/// Custom NSPanel subclass that accepts keyboard focus and handles Escape to dismiss cleanly.
private final class FloatingKeyPanel: NSPanel {
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}
