import SwiftUI
import AVFoundation
import VoomCore
import VoomApp
import VoomMeetings
import OSLog
@preconcurrency import ScreenCaptureKit

private let windowPickerLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "com.voom.app",
    category: "WindowPicker"
)

extension SCContentFilter: @retroactive @unchecked Sendable {}

struct ControlPanelView: View {
    @Environment(AppState.self) private var appState
    @State private var screenRecorder: ScreenRecorder?
    @State private var cameraOnlyRecorder: CameraOnlyRecorder?
    @State private var meetingRecorder: MeetingRecorder?
    @State private var activeCamera: CameraCapture?
    @State private var availableCameraDevices: [AVCaptureDevice] = []
    @State private var nativeWindowSelection: NativeWindowSelection?
    @State private var durationTimer: Timer?
    @State private var errorMessage: String?
    @State private var errorRecoveryAction: RecordingErrorRecoveryAction?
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

    private var recordingErrorIsPresented: Binding<Bool> {
        Binding(
            get: { errorMessage != nil },
            set: { isPresented in
                guard !isPresented else { return }
                clearRecordingError()
            }
        )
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
                if appState.isCameraEnabled && appState.recordingMode.allowsCameraOverlay {
                    Task { await startCameraPreview() }
                }
            }
            .onDisappear {
                stopCameraPreview()
                clearNativeWindowSelection()
            }
            .onChange(of: appState.isCameraEnabled) { _, enabled in
                if enabled && appState.recordingMode.allowsCameraOverlay {
                    Task { await startCameraPreview() }
                } else {
                    stopCameraPreview()
                }
            }
            .onChange(of: appState.recordingMode) { _, mode in
                if mode != .window {
                    clearNativeWindowSelection()
                }
                if !mode.allowsCameraOverlay {
                    appState.isCameraEnabled = false
                    stopCameraPreview()
                } else if appState.isCameraEnabled {
                    Task { await startCameraPreview() }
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
                    Task { await stopRecording() }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .toggleRecordingFromHotkey)) { _ in
                if isRecordingActive {
                    Task { await stopRecording() }
                } else if appState.canStartRecording {
                    Task { await startRecording() }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .startRecordingFromMeeting)) { _ in
                if appState.canStartRecording {
                    Task { await startRecordingSkippingCountdown() }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .autoStopMeetingRecording)) { _ in
                if isRecordingActive {
                    Task { await stopRecording() }
                }
            }
            .alert("Save Preset", isPresented: $showSavePreset) {
                savePresetAlertActions
            } message: {
                savePresetAlertMessage
            }
            .alert("Recording Error", isPresented: recordingErrorIsPresented) {
                if errorRecoveryAction == .screenCaptureSettings {
                    Button("Open Settings") {
                        openScreenCaptureSettings()
                        clearRecordingError()
                    }
                }
                Button("OK", role: .cancel) {
                    clearRecordingError()
                }
            } message: {
                Text(errorMessage ?? "Unknown recording error.")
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
            stopCameraPreview()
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

        // PiP position (only if camera on and not cam-only mode)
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

        // Display selector (hidden for cam-only)
        if appState.recordingMode.needsDisplayPicker {
            divider

            Button {
                Task { await pickDisplay() }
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
            Task { await startRecording() }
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
                    OverlayManager.shared.showAnnotationOverlay {
                        appState.isAnnotating = false
                    }
                } else {
                    OverlayManager.shared.hideAnnotationOverlay()
                }
            }
        }

        // Pause/Resume
        iconButton(icon: appState.recordingState == .paused ? "play.fill" : "pause.fill", dimmed: false) {
            Task { await togglePause() }
        }

        // Stop
        Button {
            Task { await stopRecording() }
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
    private var savePresetAlertActions: some View {
        TextField("Preset name", text: $presetName)
        Button("Save") {
            saveCurrentPreset()
        }
        Button("Cancel", role: .cancel) {
            presetName = ""
        }
    }

    private var savePresetAlertMessage: some View {
        Text("Enter a name for this recording configuration.")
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
        if appState.recordingMode == .window {
            return "Window..."
        }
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

    // MARK: - Camera Preview

    private func startCameraPreview() async {
        if let existing = activeCamera {
            await existing.stopCapture()
            OverlayManager.shared.hideCameraPiPImmediate()
            activeCamera = nil
        }
        let cam = CameraCapture(deviceID: appState.selectedCameraID)
        do {
            try await cam.startCapture()
            // Pre-add mic input now so session won't reconfigure (and flicker) when recording starts
            try? await cam.prepareForMic()
            let session = cam.sessionBox.session
            self.activeCamera = cam
            if let session {
                OverlayManager.shared.showCameraPiP(
                    session: session,
                    display: appState.selectedDisplay,
                    pipPosition: appState.pipPosition,
                    constrainedTo: nativeWindowSelection?.windowFrame
                )
            }
        } catch {
            print("[Voom] Camera preview failed: \(error)")
        }
    }

    private func stopCameraPreview() {
        OverlayManager.shared.hideCameraPiP()
        if let cam = activeCamera {
            Task { await cam.stopCapture() }
        }
        activeCamera = nil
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

        guard appState.isCameraEnabled, appState.recordingMode.allowsCameraOverlay else { return }
        Task { await startCameraPreview() }
    }

    private func saveCurrentPreset() {
        let trimmedName = presetName.trimmingCharacters(in: .whitespaces)
        guard !trimmedName.isEmpty else { return }

        let preset = RecordingPreset(
            name: trimmedName,
            recordingMode: appState.recordingMode,
            isCameraEnabled: appState.isCameraEnabled,
            isMicEnabled: appState.isMicEnabled,
            isSystemAudioEnabled: appState.isSystemAudioEnabled,
            pipPosition: appState.pipPosition
        )
        PresetStore.shared.add(preset)
        presetName = ""
    }

    // MARK: - Actions

    private func pickDisplay() async {
        if appState.availableDisplays.isEmpty {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                appState.availableDisplays = content.displays
                if appState.selectedDisplay == nil {
                    appState.selectedDisplay = content.displays.first
                }
            } catch {
                errorMessage = "Failed to access screen: \(error.localizedDescription)"
                return
            }
        }

        guard !appState.availableDisplays.isEmpty else { return }

        if let picked = await DisplayPicker.shared.pick(from: appState.availableDisplays) {
            appState.selectedDisplay = picked
            if appState.isCameraEnabled {
                await startCameraPreview()
            }
        }
    }

    private func startRecordingSkippingCountdown() async {
        await startRecording(skipCountdown: true)
    }

    private func selectWindowMode() async {
        guard !isWindowPickerActive else { return }

        let previousMode = appState.recordingMode
        windowPickerLogger.info("Window mode selected; previousMode=\(String(describing: previousMode), privacy: .public)")
        errorMessage = nil
        errorRecoveryAction = nil
        isWindowPickerActive = true
        appState.recordingMode = .window
        clearNativeWindowSelection()

        let previousActivationPolicy = NSApp.activationPolicy()
        windowPickerLogger.info("Preparing native picker; activationPolicy=\(String(describing: previousActivationPolicy), privacy: .public)")
        NSApp.setActivationPolicy(.regular)
        ControlPanelManager.shared.lowerForSystemPicker()

        defer {
            ControlPanelManager.shared.restoreAfterSystemPicker()
            NSApp.setActivationPolicy(previousActivationPolicy)
            windowPickerLogger.info("Native picker flow ended; restored activationPolicy=\(String(describing: previousActivationPolicy), privacy: .public)")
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
            nativeWindowSelection = selection
            moveCameraPiPIntoSelectedWindow(selection)
        } catch {
            windowPickerLogger.error("Native picker failed: \(error.localizedDescription, privacy: .public)")
            if previousMode != .window {
                appState.recordingMode = previousMode
            }
            showWindowPickerError(error)
        }
    }

    private func startRecording(skipCountdown: Bool = false) async {
        errorMessage = nil
        errorRecoveryAction = nil
        appState.recordingState = .preparing

        // Camera-only mode
        if appState.recordingMode == .cameraOnly {
            await startCameraOnlyRecording()
            return
        }

        if appState.recordingMode != .window {
            guard requestScreenCaptureAccessIfNeeded() else {
                appState.recordingState = .idle
                return
            }
        }

        // Region mode — show selector first
        if appState.recordingMode == .region {
            if let display = appState.selectedDisplay ?? appState.availableDisplays.first {
                let selector = RegionSelector()
                nonisolated(unsafe) let captureDisplay = display
                if let rect = await selector.selectRegion(on: captureDisplay) {
                    appState.selectedRegion = rect
                } else {
                    appState.recordingState = .idle
                    return
                }
            }
        }

        let selectedWindowSelection = nativeWindowSelection
        if appState.recordingMode == .window, selectedWindowSelection == nil {
            appState.recordingState = .idle
            errorMessage = "Choose a window by clicking the window icon before recording."
            return
        }

        if selectedWindowSelection == nil, appState.availableDisplays.isEmpty {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                appState.availableDisplays = content.displays
                if appState.selectedDisplay == nil {
                    appState.selectedDisplay = content.displays.first
                }
            } catch {
                appState.recordingState = .idle
                showScreenCaptureError(prefix: "Failed to access screen", error: error)
                return
            }
        }

        let display = appState.selectedDisplay ?? appState.availableDisplays.first
        if selectedWindowSelection == nil, display == nil {
            appState.recordingState = .idle
            errorMessage = "No display found"
            return
        }

        let cameraEnabled = appState.isCameraEnabled && appState.recordingMode.allowsCameraOverlay
        var camera: CameraCapture?
        if cameraEnabled {
            if let existing = activeCamera {
                camera = existing
                if let session = existing.sessionBox.session {
                    OverlayManager.shared.showCameraPiP(
                        session: session,
                        display: display,
                        pipPosition: appState.pipPosition,
                        constrainedTo: selectedWindowSelection?.windowFrame
                    )
                }
            } else {
                let cam = CameraCapture(deviceID: appState.selectedCameraID)
                do {
                    try await cam.startCapture()
                    camera = cam
                    self.activeCamera = cam
                    if let session = cam.sessionBox.session {
                        OverlayManager.shared.showCameraPiP(
                            session: session,
                            display: display,
                            pipPosition: appState.pipPosition,
                            constrainedTo: selectedWindowSelection?.windowFrame
                        )
                    }
                } catch {
                    // Camera failed, continue without it
                }
            }
        }

        if !skipCountdown {
            await CountdownOverlay.shared.run(display: display)
        }

        let micEnabled = appState.isMicEnabled

        if appState.isMeetingRecording {
            // Meeting path: use MeetingRecorder (HD/2K, 30fps, split-track diarization)
            let recorder = MeetingRecorder(stateProvider: appState)
            self.meetingRecorder = recorder

            do {
                guard let display else {
                    throw CocoaError(.featureUnsupported)
                }
                nonisolated(unsafe) let captureDisplay = display
                try await recorder.startRecording(
                    display: captureDisplay,
                    micEnabled: micEnabled
                )
                appState.recordingState = .recording
                appState.recordingDuration = 0
                startDurationTimer()
            } catch {
                appState.recordingState = .idle
                OverlayManager.shared.hideCameraPiP()
                if let cam = activeCamera { await cam.stopCapture() }
                activeCamera = nil
                meetingRecorder = nil
                showScreenCaptureError(prefix: "Recording failed", error: error)
            }
        } else {
            // Regular screen recording path
            let recorder = ScreenRecorder(stateProvider: appState)
            self.screenRecorder = recorder
            let systemAudioEnabled = appState.isSystemAudioEnabled
            let pipPosition = appState.pipPosition
            let cropRect = appState.selectedRegion
            let pipWinNum = OverlayManager.shared.cameraPanelWindowNumber
            let annotationWinNum = OverlayManager.shared.annotationWindowNumber

            do {
                nonisolated(unsafe) let captureDisplay = display
                try await recorder.startRecording(
                    display: captureDisplay,
                    cameraEnabled: cameraEnabled,
                    micEnabled: micEnabled,
                    systemAudioEnabled: systemAudioEnabled,
                    pipPosition: pipPosition,
                    existingCamera: camera,
                    cropRect: cropRect,
                    contentFilter: selectedWindowSelection?.filter,
                    pipWindowNumber: pipWinNum,
                    annotationWindowNumber: annotationWinNum
                )
                if selectedWindowSelection != nil {
                    nativeWindowSelection = nil
                }
                appState.recordingState = .recording
                appState.recordingDuration = 0
                startDurationTimer()
            } catch {
                appState.recordingState = .idle
                OverlayManager.shared.hideCameraPiP()
                if let cam = activeCamera { await cam.stopCapture() }
                activeCamera = nil
                if selectedWindowSelection != nil {
                    nativeWindowSelection = nil
                }
                showScreenCaptureError(prefix: "Recording failed", error: error)
            }
        }
    }

    private func startCameraOnlyRecording() async {
        var camera: CameraCapture?
        if let existing = activeCamera {
            camera = existing
        } else {
            let cam = CameraCapture(deviceID: appState.selectedCameraID)
            do {
                try await cam.startCapture()
                camera = cam
                self.activeCamera = cam
            } catch {
                appState.recordingState = .idle
                errorMessage = "Camera failed: \(error.localizedDescription)"
                return
            }
        }

        let recorder = CameraOnlyRecorder(stateProvider: appState)
        self.cameraOnlyRecorder = recorder
        let micEnabled = appState.isMicEnabled

        do {
            try await recorder.startRecording(
                micEnabled: micEnabled,
                existingCamera: camera
            )
            appState.recordingState = .recording
            appState.recordingDuration = 0
            startDurationTimer()
        } catch {
            appState.recordingState = .idle
            if let cam = activeCamera { await cam.stopCapture() }
            activeCamera = nil
            cameraOnlyRecorder = nil
            errorMessage = "Recording failed: \(error.localizedDescription)"
        }
    }

    private func stopRecording() async {
        appState.recordingState = .stopping
        stopDurationTimer()

        var recordingID: UUID?
        if let recorder = cameraOnlyRecorder {
            recordingID = await recorder.stopRecording()
            cameraOnlyRecorder = nil
        } else if let recorder = meetingRecorder {
            recordingID = await recorder.stopRecording()
            meetingRecorder = nil
        } else if let recorder = screenRecorder {
            recordingID = await recorder.stopRecording()
            screenRecorder = nil
        }

        appState.recordingState = .idle
        appState.selectedRegion = nil
        appState.isMeetingRecording = false
        appState.isAnnotating = false
        nativeWindowSelection = nil
        OverlayManager.shared.hideAnnotationOverlay()

        // PiP stays visible if camera is enabled (session is still running)
        if !appState.isCameraEnabled || appState.recordingMode == .cameraOnly {
            OverlayManager.shared.hideCameraPiP()
            if let cam = activeCamera {
                Task { await cam.stopCapture() }
            }
            activeCamera = nil
        }

        if recordingID != nil {
            appState.selectedRecordingID = recordingID
            onOpenLibrary()
        }
    }

    private func togglePause() async {
        if let recorder = cameraOnlyRecorder {
            if appState.recordingState == .paused {
                await recorder.resume()
                appState.recordingState = .recording
                startDurationTimer()
            } else {
                await recorder.pause()
                appState.recordingState = .paused
                stopDurationTimer()
            }
        } else if let recorder = meetingRecorder {
            if appState.recordingState == .paused {
                await recorder.resume()
                appState.recordingState = .recording
                startDurationTimer()
            } else {
                await recorder.pause()
                appState.recordingState = .paused
                stopDurationTimer()
            }
        } else if let recorder = screenRecorder {
            if appState.recordingState == .paused {
                await recorder.resume()
                appState.recordingState = .recording
                startDurationTimer()
            } else {
                await recorder.pause()
                appState.recordingState = .paused
                stopDurationTimer()
            }
        }
    }

    private func startDurationTimer() {
        durationTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            Task { @MainActor in
                appState.recordingDuration += 1
            }
        }
    }

    private func stopDurationTimer() {
        durationTimer?.invalidate()
        durationTimer = nil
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

    private func clearNativeWindowSelection() {
        guard nativeWindowSelection != nil else { return }
        nativeWindowSelection = nil
    }

    private func moveCameraPiPIntoSelectedWindow(_ selection: NativeWindowSelection) {
        guard appState.isCameraEnabled,
              let session = activeCamera?.sessionBox.session else {
            return
        }

        OverlayManager.shared.showCameraPiP(
            session: session,
            display: appState.selectedDisplay,
            pipPosition: appState.pipPosition,
            constrainedTo: selection.windowFrame
        )
    }

    private func requestScreenCaptureAccessIfNeeded() -> Bool {
        if CGPreflightScreenCaptureAccess() {
            return true
        }

        if CGRequestScreenCaptureAccess() {
            return true
        }

        showScreenCapturePermissionError()
        return false
    }

    private func showWindowPickerError(_ error: Error) {
        if isScreenCapturePermissionError(error) {
            showScreenCapturePermissionError()
        } else {
            errorMessage = "Window picker failed: \(error.localizedDescription)"
            errorRecoveryAction = nil
        }
    }

    private func showScreenCaptureError(prefix: String, error: Error) {
        if isScreenCapturePermissionError(error) {
            showScreenCapturePermissionError()
        } else {
            errorMessage = "\(prefix): \(error.localizedDescription)"
            errorRecoveryAction = nil
        }
    }

    private func showScreenCapturePermissionError() {
        errorMessage = """
        Voom Debug needs Screen & System Audio Recording permission to list and record windows. Enable it in System Settings, then quit and reopen Voom Debug if macOS still reports it as denied.
        """
        errorRecoveryAction = .screenCaptureSettings
    }

    private func clearRecordingError() {
        errorMessage = nil
        errorRecoveryAction = nil
    }

    private func isScreenCapturePermissionError(_ error: Error) -> Bool {
        let description = error.localizedDescription.lowercased()
        return description.contains("tcc")
            || description.contains("declined")
            || description.contains("not authorized")
            || description.contains("permission")
    }

    private func openScreenCaptureSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") else {
            return
        }
        NSWorkspace.shared.open(url)
    }
}

private enum RecordingErrorRecoveryAction {
    case screenCaptureSettings
}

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

private extension RecordingMode {
    var allowsCameraOverlay: Bool {
        self != .cameraOnly
    }

    var needsDisplayPicker: Bool {
        self == .fullScreen || self == .region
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
