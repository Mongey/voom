import SwiftUI
import AVFoundation
import OSLog
@preconcurrency import ScreenCaptureKit
import VoomCore
import VoomApp
import VoomMeetings

private let windowPickerLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "com.voom.app",
    category: "WindowPicker"
)

extension SCContentFilter: @retroactive @unchecked Sendable {}

struct ControlPanelView: View {
    @Environment(AppState.self) private var appState
    @State private var session = RecordingSessionController.shared
    @State private var availableCameraDevices: [AVCaptureDevice] = []
    @State private var isWindowPickerActive = false
    @State private var isRecordHovered = false
    @State private var showSavePreset = false
    @State private var presetName = ""

    let onOpenLibrary: () -> Void
    let onQuit: () -> Void
    let onDismiss: () -> Void

    private var isRecordingActive: Bool {
        appState.recordingState == .recording || appState.recordingState == .paused
    }

    var body: some View {
        barContent
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
            .background(VoomTheme.backgroundPrimary)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(VoomTheme.borderMedium, lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.5), radius: 20, y: 8)
            .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
            .padding(40)
            .fixedSize()
            .preferredColorScheme(.dark)
            .animation(.spring(response: 0.4, dampingFraction: 0.85), value: isRecordingActive)
            .animation(.spring(response: 0.3, dampingFraction: 0.85), value: appState.isCameraEnabled)
            .onAppear {
                refreshCameraDevices()
                if appState.isCameraEnabled {
                    Task { await session.startCameraPreview() }
                }
            }
            .onDisappear {
                if !isRecordingActive {
                    session.stopCameraPreview()
                }
                clearNativeWindowSelection()
            }
            .onChange(of: appState.isCameraEnabled) { _, enabled in
                if enabled {
                    Task { await session.startCameraPreview() }
                } else {
                    session.stopCameraPreview()
                }
            }
            .onChange(of: appState.recordingMode) { _, mode in
                if mode != .window {
                    clearNativeWindowSelection()
                }
                if !mode.allowsCameraOverlay {
                    appState.isCameraEnabled = false
                }
            }
            .onChange(of: appState.pipPosition) { _, newPosition in
                guard appState.isCameraEnabled, OverlayManager.shared.isCameraShowing else { return }
                OverlayManager.shared.moveCameraPiP(to: newPosition)
            }
            .onChange(of: appState.recordingState) { oldValue, newValue in
                let wasRecording = oldValue == .recording || oldValue == .paused
                let isNowRecording = newValue == .recording || newValue == .paused
                if wasRecording != isNowRecording {
                    if let delegate = NSApp.delegate as? AppDelegate {
                        delegate.updateStatusIcon(recording: isNowRecording)
                    }
                    // Re-center panel after morph completes
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(0.05))
                        ControlPanelManager.shared.recenterPanel(appState: appState)
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .stopRecordingFromMenuBar)) { _ in
                if isRecordingActive {
                    Task { await stopAndOpenLibrary() }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .toggleRecordingFromHotkey)) { _ in
                if isRecordingActive {
                    Task { await stopAndOpenLibrary() }
                } else if appState.canStartRecording {
                    Task { await session.startRecording() }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .startRecordingFromMeeting)) { _ in
                if appState.canStartRecording {
                    Task { await session.startRecording(skipCountdown: true) }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .autoStopMeetingRecording)) { _ in
                if isRecordingActive {
                    Task { await stopAndOpenLibrary() }
                }
            }
            .alert("Recording Error", isPresented: Binding(
                get: { session.errorMessage != nil },
                set: { if !$0 { session.errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) { session.errorMessage = nil }
            } message: {
                Text(session.errorMessage ?? "")
            }
            .alert("Save Preset", isPresented: $showSavePreset) {
                TextField("Preset name", text: $presetName)
                Button("Save") {
                    guard !presetName.trimmingCharacters(in: .whitespaces).isEmpty else { return }
                    let preset = RecordingPreset(
                        name: presetName.trimmingCharacters(in: .whitespaces),
                        recordingMode: appState.recordingMode,
                        isCameraEnabled: appState.isCameraEnabled,
                        isMicEnabled: appState.isMicEnabled,
                        isSystemAudioEnabled: appState.isSystemAudioEnabled,
                        pipPosition: appState.pipPosition
                    )
                    PresetStore.shared.add(preset)
                    presetName = ""
                }
                Button("Cancel", role: .cancel) {
                    presetName = ""
                }
            } message: {
                Text("Enter a name for this recording configuration.")
            }
    }

    private func stopAndOpenLibrary() async {
        let recordingID = await session.stopRecording()
        if let recordingID {
            appState.selectedRecordingID = recordingID
            onOpenLibrary()
        }
    }

    // MARK: - Bar Content

    @ViewBuilder
    private var barContent: some View {
        HStack(spacing: 0) {
            if isRecordingActive {
                recordingContent
            } else {
                idleContent
            }
        }
    }

    // MARK: - Idle Content

    @ViewBuilder
    private var idleContent: some View {
        // Dismiss button
        iconButton(icon: "xmark", dimmed: true) {
            session.stopCameraPreview()
            onDismiss()
        }

        // Open library
        iconButton(icon: "square.grid.2x2", dimmed: true) {
            onOpenLibrary()
        }

        // Presets
        Menu {
            let presetStore = PresetStore.shared
            ForEach(presetStore.presets) { preset in
                Button(preset.name) {
                    appState.recordingMode = preset.recordingMode
                    appState.isCameraEnabled = preset.recordingMode.allowsCameraOverlay && preset.isCameraEnabled
                    appState.isMicEnabled = preset.isMicEnabled
                    appState.isSystemAudioEnabled = preset.isSystemAudioEnabled
                    appState.pipPosition = preset.pipPosition
                }
            }

            if !presetStore.presets.isEmpty {
                Divider()
            }

            Button("Save Current as Preset...") {
                showSavePreset = true
            }

            if !presetStore.presets.isEmpty {
                Menu("Manage...") {
                    ForEach(presetStore.presets) { preset in
                        Button("Delete \"\(preset.name)\"", role: .destructive) {
                            presetStore.delete(preset)
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 12))
                .foregroundStyle(VoomTheme.textSecondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()

        divider

        // Mode picker
        modePicker

        divider

        // Toggle buttons
        HStack(spacing: 2) {
            if appState.recordingMode.allowsCameraOverlay {
                toggleButton(icon: "camera.fill", isOn: appState.isCameraEnabled) {
                    appState.isCameraEnabled.toggle()
                }
            }
            toggleButton(icon: "mic.fill", isOn: appState.isMicEnabled) {
                appState.isMicEnabled.toggle()
            }
            if appState.recordingMode != .cameraOnly {
                toggleButton(icon: "speaker.wave.2.fill", isOn: appState.isSystemAudioEnabled) {
                    appState.isSystemAudioEnabled.toggle()
                }
            }
        }

        if appState.isCameraEnabled || appState.recordingMode == .cameraOnly {
            divider
            cameraMenu
        }

        // PiP position (only if camera on and mode allows a camera overlay)
        if appState.isCameraEnabled && appState.recordingMode.allowsCameraOverlay {
            divider

            Menu {
                ForEach(PiPPosition.allCases, id: \.self) { pos in
                    Button(pos.label) { appState.pipPosition = pos }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "pip")
                        .font(.system(size: 11))
                    Text(appState.pipPosition.label)
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(VoomTheme.textSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(VoomTheme.backgroundHover)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(VoomTheme.borderSubtle, lineWidth: 0.5)
                )
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }

        // Display selector (only for modes that pick a display up front)
        if appState.recordingMode.needsDisplayPicker {
            divider

            Button {
                Task { await session.pickDisplay() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "display")
                        .font(.system(size: 11))
                    Text(displayLabel)
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(VoomTheme.textSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(VoomTheme.backgroundHover)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(VoomTheme.borderSubtle, lineWidth: 0.5)
                )
            }
            .buttonStyle(.plain)
        }

        divider

        // Record button
        Button {
            Task { await session.startRecording() }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(Color.white)
                    .frame(width: 7, height: 7)
                Text("Record")
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(VoomTheme.accentRed)
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .shadow(color: VoomTheme.accentRed.opacity(0.3), radius: 8)
        .opacity(isRecordHovered ? 0.85 : 1.0)
        .animation(.easeOut(duration: 0.1), value: isRecordHovered)
        .onHover { isRecordHovered = $0 }
        .disabled(appState.recordingState == .preparing || isWindowPickerActive)
    }

    // MARK: - Mode Picker

    @ViewBuilder
    private var modePicker: some View {
        HStack(spacing: 2) {
            modeButton(icon: "display", mode: .fullScreen)
            modeButton(icon: "macwindow", mode: .window)
            modeButton(icon: "rectangle.dashed", mode: .region)
            modeButton(icon: "camera.fill", mode: .cameraOnly)
        }
    }

    @ViewBuilder
    private func modeButton(icon: String, mode: RecordingMode) -> some View {
        Button {
            if mode == .window {
                Task { await selectWindowMode() }
            } else {
                appState.recordingMode = mode
            }
        } label: {
            Image(systemName: icon)
                .font(.system(size: 11))
                .foregroundStyle(appState.recordingMode == mode ? .white : VoomTheme.textQuaternary)
                .frame(width: 28, height: 28)
                .background(appState.recordingMode == mode ? VoomTheme.borderMedium : Color.clear)
                .clipShape(Circle())
                .overlay(
                    Circle()
                        .strokeBorder(appState.recordingMode == mode ? VoomTheme.borderSubtle : Color.clear, lineWidth: 0.5)
                )
        }
        .buttonStyle(.plain)
        .disabled(isWindowPickerActive)
    }

    // MARK: - Recording Content

    @ViewBuilder
    private var recordingContent: some View {
        Spacer().frame(width: 8)

        // Pulsing dot + label
        HStack(spacing: 8) {
            Circle()
                .fill(VoomTheme.accentRed)
                .frame(width: 10, height: 10)
                .opacity(appState.recordingState == .paused ? 0.4 : 1.0)
                .animation(
                    appState.recordingState == .paused
                        ? .default
                        : .easeInOut(duration: 1.2).repeatForever(autoreverses: true),
                    value: appState.recordingState
                )

            Text(appState.recordingState == .paused ? "Paused" : "Recording")
                .font(.system(.caption, weight: .medium))
                .foregroundStyle(appState.recordingState == .paused ? VoomTheme.textSecondary : .white)
                .contentTransition(.interpolate)
        }

        divider

        // Timer
        Text(appState.formattedDuration)
            .font(.system(.title3, design: .monospaced, weight: .medium))
            .foregroundStyle(.white)
            .monospacedDigit()
            .contentTransition(.numericText(countsDown: false))
            .animation(.snappy(duration: 0.25), value: appState.formattedDuration)

        divider

        // Annotation toggle (screen modes only)
        if appState.recordingMode != .cameraOnly {
            toggleButton(icon: "pencil.tip", isOn: appState.isAnnotating) {
                appState.isAnnotating.toggle()
                if appState.isAnnotating {
                    OverlayManager.shared.showAnnotationOverlay()
                } else {
                    OverlayManager.shared.hideAnnotationOverlay()
                }
            }
        }

        // Pause/Resume
        iconButton(icon: appState.recordingState == .paused ? "play.fill" : "pause.fill", dimmed: false) {
            Task { await session.togglePause() }
        }

        // Stop
        Button {
            Task { await stopAndOpenLibrary() }
        } label: {
            Image(systemName: "stop.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(VoomTheme.accentRed.opacity(0.7))
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Shared Components

    private var divider: some View {
        Rectangle()
            .fill(VoomTheme.borderSubtle)
            .frame(width: 1, height: 20)
            .padding(.horizontal, 8)
    }

    @ViewBuilder
    private func iconButton(icon: String, dimmed: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(dimmed ? VoomTheme.textTertiary : .white)
                .frame(width: 32, height: 32)
                .background(VoomTheme.backgroundSelected)
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func toggleButton(icon: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13))
                .foregroundStyle(isOn ? Color.white : VoomTheme.textQuaternary)
                .frame(width: 32, height: 32)
                .background(isOn ? VoomTheme.borderMedium : Color.clear)
                .clipShape(Circle())
                .overlay(
                    Circle()
                        .strokeBorder(isOn ? VoomTheme.borderSubtle : Color.clear, lineWidth: 0.5)
                )
        }
        .buttonStyle(.plain)
    }

    private var displayLabel: String {
        if let display = appState.selectedDisplay {
            if let index = appState.availableDisplays.firstIndex(where: { $0.displayID == display.displayID }) {
                return "Display \(index + 1)"
            }
            return "Display \(display.displayID)"
        }
        return "Select..."
    }

    private var cameraLabel: String {
        guard !availableCameraDevices.isEmpty else { return "No Camera" }
        let selectedID = appState.selectedCameraID
        let device = selectedID.flatMap { id in
            availableCameraDevices.first { $0.uniqueID == id }
        } ?? availableCameraDevices.first
        return device?.localizedName ?? "Camera"
    }

    @ViewBuilder
    private var cameraMenu: some View {
        Menu {
            Button("Refresh Cameras") {
                refreshCameraDevices()
            }

            if !availableCameraDevices.isEmpty {
                Divider()
            }

            ForEach(availableCameraDevices, id: \.uniqueID) { device in
                Button {
                    selectCamera(device)
                } label: {
                    if appState.selectedCameraID == device.uniqueID
                        || (appState.selectedCameraID == nil && device.uniqueID == availableCameraDevices.first?.uniqueID) {
                        Label(device.localizedName, systemImage: "checkmark")
                    } else {
                        Text(device.localizedName)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "video.fill")
                    .font(.system(size: 11))
                Text(cameraLabel)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 120)
            }
            .foregroundStyle(VoomTheme.textSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(VoomTheme.backgroundHover)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(VoomTheme.borderSubtle, lineWidth: 0.5)
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Camera")
    }

    private func refreshCameraDevices() {
        availableCameraDevices = CameraCapture.availableVideoDevices()
        if let selectedID = appState.selectedCameraID,
           !availableCameraDevices.contains(where: { $0.uniqueID == selectedID }) {
            appState.selectedCameraID = availableCameraDevices.first?.uniqueID
        }
    }

    private func selectCamera(_ device: AVCaptureDevice) {
        guard appState.selectedCameraID != device.uniqueID else { return }
        appState.selectedCameraID = device.uniqueID
        refreshCameraDevices()

        guard appState.isCameraEnabled, appState.recordingMode != .cameraOnly else { return }
        Task { await session.startCameraPreview() }
    }

    // MARK: - Window Selection

    /// Presents the system single-window picker. On success the chosen window's
    /// content filter is handed to the session for the next `.window` recording.
    private func selectWindowMode() async {
        guard !isWindowPickerActive else { return }

        let previousMode = appState.recordingMode
        windowPickerLogger.info("Window mode selected; previousMode=\(String(describing: previousMode), privacy: .public)")
        session.errorMessage = nil
        isWindowPickerActive = true
        appState.recordingMode = .window
        clearNativeWindowSelection()

        let previousActivationPolicy = NSApp.activationPolicy()
        NSApp.setActivationPolicy(.regular)
        ControlPanelManager.shared.lowerForSystemPicker()

        defer {
            ControlPanelManager.shared.restoreAfterSystemPicker()
            NSApp.setActivationPolicy(previousActivationPolicy)
            isWindowPickerActive = false
        }

        do {
            guard let selection = try await NativeWindowPicker.shared.pickWindow(
                excludedWindowIDs: currentVoomWindowIDs()
            ) else {
                windowPickerLogger.info("Native picker returned no selection")
                if previousMode != .window {
                    appState.recordingMode = previousMode
                }
                return
            }
            windowPickerLogger.info("Native picker returned a window filter")
            session.pendingWindowFilter = selection.filter
        } catch {
            windowPickerLogger.error("Native picker failed: \(error.localizedDescription, privacy: .public)")
            if previousMode != .window {
                appState.recordingMode = previousMode
            }
            showWindowPickerError(error)
        }
    }

    private func clearNativeWindowSelection() {
        session.pendingWindowFilter = nil
    }

    private func currentVoomWindowIDs() -> [Int] {
        var windowIDs = NSApp.windows.map(\.windowNumber)
        if let pipWindowNumber = OverlayManager.shared.cameraPanelWindowNumber {
            windowIDs.append(pipWindowNumber)
        }
        if let annotationWindowNumber = OverlayManager.shared.annotationWindowNumber {
            windowIDs.append(annotationWindowNumber)
        }
        return windowIDs
    }

    private func showWindowPickerError(_ error: Error) {
        session.errorMessage = "Window picker failed: \(error.localizedDescription)"
    }
}

// MARK: - Native Window Picker

private struct NativeWindowSelection: @unchecked Sendable {
    let filter: SCContentFilter
    let windowFrame: CGRect?
}

private enum NativeWindowPickerError: LocalizedError {
    case controlCenterTerminated

    var errorDescription: String? {
        switch self {
        case .controlCenterTerminated:
            "macOS Control Center crashed while presenting the native window picker."
        }
    }
}

@MainActor
private final class NativeWindowPicker: NSObject, SCContentSharingPickerObserver {
    static let shared = NativeWindowPicker()

    private var continuation: CheckedContinuation<NativeWindowSelection?, Error>?
    private var pickerStream: SCStream?

    func pickWindow(excludedWindowIDs: [Int]) async throws -> NativeWindowSelection? {
        guard continuation == nil else {
            windowPickerLogger.error("Ignoring picker request because another picker continuation is active")
            throw CocoaError(.userCancelled)
        }

        windowPickerLogger.info("Starting native picker request; excludedWindowCount=\(excludedWindowIDs.count, privacy: .public)")
        let stream = try await makePickerStream(excludedWindowIDs: excludedWindowIDs)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                self.pickerStream = stream

                var configuration = SCContentSharingPickerConfiguration()
                configuration.allowedPickerModes = .singleWindow
                configuration.excludedWindowIDs = excludedWindowIDs
                configuration.excludedBundleIDs = Bundle.main.bundleIdentifier.map { [$0] } ?? []
                configuration.allowsChangingSelectedContent = true

                let picker = SCContentSharingPicker.shared
                picker.setConfiguration(configuration, for: stream)
                picker.maximumStreamCount = nil
                picker.isActive = true
                picker.add(self)
                windowPickerLogger.info("Native picker configured; isActive=\(picker.isActive, privacy: .public)")
                NSApp.activate(ignoringOtherApps: true)
                Task { @MainActor in
                    await Task.yield()
                    guard self.continuation != nil else { return }
                    windowPickerLogger.info("Calling SCContentSharingPicker.present(for:)")
                    picker.present(for: stream)
                    windowPickerLogger.info("SCContentSharingPicker.present(for:) returned")
                    await self.failIfControlCenterTerminated()
                }
            }
        } onCancel: {
            Task { @MainActor in
                windowPickerLogger.info("Native picker task cancelled")
                NativeWindowPicker.shared.finish(.success(nil))
            }
        }
    }

    private func makePickerStream(excludedWindowIDs: [Int]) async throws -> SCStream {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw CocoaError(.featureUnsupported)
        }

        let voomApp = Bundle.main.bundleIdentifier.flatMap { bundleID in
            content.applications.first { $0.bundleIdentifier == bundleID }
        }
        let excludedWindows = content.windows.filter { window in
            excludedWindowIDs.contains(Int(window.windowID))
        }

        let filter: SCContentFilter
        if let voomApp {
            filter = SCContentFilter(
                display: display,
                excludingApplications: [voomApp],
                exceptingWindows: []
            )
        } else {
            filter = SCContentFilter(
                display: display,
                excludingWindows: excludedWindows
            )
        }

        let configuration = SCStreamConfiguration()
        configuration.width = max(2, display.width)
        configuration.height = max(2, display.height)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)

        return SCStream(filter: filter, configuration: configuration, delegate: nil)
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        windowPickerLogger.info("Native picker cancel callback; hasStream=\((stream != nil), privacy: .public)")
        Task { @MainActor in
            finish(.success(nil))
        }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        windowPickerLogger.info("Native picker update callback; hasStream=\((stream != nil), privacy: .public)")
        Task { @MainActor in
            let windowFrame = await appKitWindowFrame(for: filter)
            windowPickerLogger.info("Native picker windowFrame=\(String(describing: windowFrame), privacy: .public)")
            finish(.success(NativeWindowSelection(filter: filter, windowFrame: windowFrame)))
        }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        windowPickerLogger.error("Native picker start failure callback: \(error.localizedDescription, privacy: .public)")
        Task { @MainActor in
            finish(.failure(error))
        }
    }

    private func failIfControlCenterTerminated() async {
        try? await Task.sleep(for: .milliseconds(500))
        guard continuation != nil else { return }

        let controlCenterApps = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.apple.controlcenter"
        )
        if controlCenterApps.isEmpty {
            windowPickerLogger.error("Control Center terminated after native picker presentation")
            finish(.failure(NativeWindowPickerError.controlCenterTerminated))
        }
    }

    private func appKitWindowFrame(for filter: SCContentFilter) async -> CGRect? {
        let contentInfo = SCShareableContent.info(for: filter)
        let contentRect = contentInfo.contentRect
        guard contentRect.width > 0, contentRect.height > 0 else { return nil }

        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let display = display(containing: contentRect, in: content.displays),
              let screen = screen(for: display) else {
            return nil
        }

        let relativeX = contentRect.minX - display.frame.minX
        let relativeYFromTop = contentRect.minY - display.frame.minY
        return CGRect(
            x: screen.frame.minX + relativeX,
            y: screen.frame.maxY - relativeYFromTop - contentRect.height,
            width: contentRect.width,
            height: contentRect.height
        )
    }

    private func display(containing rect: CGRect, in displays: [SCDisplay]) -> SCDisplay? {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        return displays.first { $0.frame.contains(center) }
            ?? displays.first { $0.frame.intersects(rect) }
            ?? displays.first
    }

    private func screen(for display: SCDisplay) -> NSScreen? {
        NSScreen.screens.first {
            $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID == CGDirectDisplayID(display.displayID)
        }
    }

    private func finish(_ result: Result<NativeWindowSelection?, Error>) {
        guard let continuation else { return }
        self.continuation = nil

        let picker = SCContentSharingPicker.shared
        picker.remove(self)
        if let pickerStream {
            picker.setConfiguration(nil, for: pickerStream)
        }
        picker.maximumStreamCount = nil
        picker.isActive = false
        pickerStream = nil
        windowPickerLogger.info("Native picker cleaned up")

        switch result {
        case .success(let filter):
            continuation.resume(returning: filter)
        case .failure(let error):
            continuation.resume(throwing: error)
        }
    }
}
