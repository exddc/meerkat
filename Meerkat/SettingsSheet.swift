import AppKit
import SwiftData
import SwiftUI

struct SettingsSheet: View {
    @ObservedObject private var syncController: ICloudSyncController
    var onBack: () -> Void
    var canCheckForUpdates: Bool
    var onCheckForUpdates: () -> Void

    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Camera.sortIndex) private var cameras: [Camera]
    @AppStorage(AppInfo.cameraLabelVisibilityKey) private var cameraLabelVisibility = CameraLabelVisibility.always
    @AppStorage(BackgroundStreaming.enabledKey) private var backgroundStreamingEnabled = BackgroundStreaming.defaultEnabled
    @StateObject private var launchAtLoginController = LaunchAtLoginController()
    @State private var cameraPendingRemoval: Camera?
    @State private var dirtyCameraIDs: Set<UUID> = []
    @State private var pendingSave: Task<Void, Never>?
    @State private var saveErrorMessage: String?

    init(
        syncController: ICloudSyncController? = nil,
        onBack: @escaping () -> Void = {},
        canCheckForUpdates: Bool = false,
        onCheckForUpdates: @escaping () -> Void = {}
    ) {
        _syncController = ObservedObject(wrappedValue: syncController ?? .preview())
        self.onBack = onBack
        self.canCheckForUpdates = canCheckForUpdates
        self.onCheckForUpdates = onCheckForUpdates
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            ScrollView {
                VStack(spacing: 12) {
                    SettingsGroup(
                        title: "Cameras"
                    ) {
                        Button {
                            addCamera()
                        } label: {
                            Label("Add camera", systemImage: "plus")
                        }
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .controlSize(.small)
                        .accessibilityIdentifier("settings-add-camera")

                        ForEach(cameras) { camera in
                            CameraRow(camera: camera, syncController: syncController) {
                                cameraPendingRemoval = camera
                            } onDuplicate: {
                                duplicate(camera)
                            } onChange: {
                                dirtyCameraIDs.insert(camera.cameraID)
                                scheduleSave()
                            } onFlush: { didFlushChanges in
                                if didFlushChanges {
                                    dirtyCameraIDs.insert(camera.cameraID)
                                }
                                flushPendingSave()
                            }
                        }
                    }

                    SettingsGroup(
                        title: "General"
                    ) {
                        SettingsSurface {
                            VStack(alignment: .leading, spacing: 8) {
                                Toggle(isOn: launchAtLoginBinding) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text("Start Meerkat at login")
                                        Text(launchAtLoginDetail)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .disabled(launchAtLoginController.isUpdating)
                                .accessibilityIdentifier("settings-start-at-login")

                                if launchAtLoginController.requiresApproval {
                                    Button("Open Login Items…") {
                                        launchAtLoginController.openSystemSettings()
                                    }
                                    .controlSize(.small)
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                                    .accessibilityIdentifier("settings-open-login-items")
                                }
                            }
                        }
                    }

                    SettingsGroup(
                        title: "iCloud"
                    ) {
                        SettingsSurface {
                            Toggle(isOn: iCloudSyncBinding) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Sync with iCloud")
                                    Text(iCloudSyncDetail)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .disabled(syncController.availability == .unavailable)
                            .accessibilityIdentifier("settings-icloud-sync")
                        }
                    }

                    SettingsGroup(
                        title: "Display"
                    ) {
                        SettingsSurface {
                            VStack(spacing: 10) {
                                LabeledContent("Show camera labels") {
                                    Spacer()
                                    Picker("Show camera labels", selection: $cameraLabelVisibility) {
                                        ForEach(CameraLabelVisibility.allCases, id: \.self) { option in
                                            Text(option.title).tag(option)
                                        }
                                    }
                                    .pickerStyle(.menu)
                                    .labelsHidden()
                                    .fixedSize()
                                    .accessibilityIdentifier("settings-show-camera-labels")
                                }
                            }
                        }
                    }

                    SettingsGroup(
                        title: "Playback"
                    ) {
                        SettingsSurface {
                            Toggle(isOn: $backgroundStreamingEnabled) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Stream in the background")
                                    Text("Keeps camera streams ready while the panel is closed and uses slightly more system resources")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityIdentifier("settings-background-streaming")
                        }
                    }

                    SettingsGroup(
                        title: "Updates"
                    ) {
                        SettingsSurface {
                            LabeledContent("Keep Meerkat up to date") {
                                Spacer()
                                Button("Check for Updates…", action: onCheckForUpdates)
                                    .controlSize(.small)
                                    .disabled(!canCheckForUpdates)
                                    .accessibilityIdentifier("settings-check-for-updates")
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }

            Divider()

            HStack {
                Text("Meerkat \(AppInfo.version)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Meerkat \(AppInfo.version)")
                    .accessibilityIdentifier("settings-version")

                Spacer()

                Button("Quit Meerkat", role: .destructive) {
                    NSApplication.shared.terminate(nil)
                }
                .accessibilityIdentifier("settings-quit")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        .background(SettingsFocusDismissal())
        .allowsHitTesting(cameraPendingRemoval == nil)
        .accessibilityHidden(cameraPendingRemoval != nil)
        .overlay {
            if let camera = cameraPendingRemoval {
                removalConfirmation(for: camera)
            }
        }
        .alert(
            "Could not save cameras",
            isPresented: Binding(
                get: { saveErrorMessage != nil },
                set: { if !$0 { saveErrorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                saveErrorMessage = nil
            }
        } message: {
            if let saveErrorMessage {
                Text(saveErrorMessage)
            }
        }
        .alert(
            "Could not update login setting",
            isPresented: Binding(
                get: { launchAtLoginController.errorMessage != nil },
                set: { if !$0 { launchAtLoginController.errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                launchAtLoginController.errorMessage = nil
            }
        } message: {
            if let errorMessage = launchAtLoginController.errorMessage {
                Text(errorMessage)
            }
        }
        .onAppear {
            launchAtLoginController.refresh()
        }
        .onChange(of: cameraLabelVisibility) { _, newValue in
            syncController.pushCameraLabelVisibility(newValue)
        }
        .onChange(of: backgroundStreamingEnabled) { _, newValue in
            syncController.pushBackgroundStreamingEnabled(newValue)
        }
        .onDisappear {
            flushPendingSave()
        }
    }

    private var iCloudSyncBinding: Binding<Bool> {
        Binding(
            get: { syncController.isEnabled },
            set: { syncController.setEnabled($0) }
        )
    }

    private var iCloudSyncDetail: String {
        switch syncController.availability {
        case .unavailable:
            "iCloud sync is unavailable in this build"
        case .signedOut:
            "Sign in to iCloud in System Settings to sync across your Macs"
        case .available:
            syncController.isEnabled
                ? "Syncs cameras, credentials, and settings across your Macs"
                : "Cameras and settings are only stored on this Mac"
        }
    }

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { launchAtLoginController.isEnabled },
            set: { launchAtLoginController.setEnabled($0) }
        )
    }

    private var launchAtLoginDetail: String {
        if launchAtLoginController.requiresApproval {
            "Approval is required in System Settings"
        } else {
            "Opens automatically when you log in"
        }
    }

    private var headerBar: some View {
        HStack {
            Button(action: onBack) {
                Label("Back", systemImage: "chevron.backward")
                    .labelStyle(.iconOnly)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(-14)
            .accessibilityLabel("Back")
            .accessibilityIdentifier("settings-back")

            Text("Settings")
                .accessibilityIdentifier("settings-title")

            Spacer()
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(.background)
    }

    private func addCamera() {
        modelContext.insert(
            Camera(
                name: "",
                streamURLString: "",
                sortIndex: (cameras.map(\.sortIndex).max() ?? -1) + 1
            )
        )
        saveChanges()
    }

    private func remove(_ camera: Camera) {
        let cameraID = camera.cameraID
        dirtyCameraIDs.remove(cameraID)
        modelContext.delete(camera)
        saveChanges()
        syncController.recordCameraDeletion(cameraID: cameraID)
    }

    private func duplicate(_ camera: Camera) {
        flushPendingSave()
        let copy = camera.duplicate(among: cameras)
        copy.credentialVersion = syncController.copyCredentials(
            from: camera.cameraID,
            to: copy.cameraID
        )
        modelContext.insert(copy)
        dirtyCameraIDs.insert(copy.cameraID)
        saveChanges()
    }

    private func displayName(for camera: Camera) -> String {
        camera.name.isEmpty ? "this camera" : "“\(camera.name)”"
    }

    private func removalConfirmation(for camera: Camera) -> some View {
        ZStack {
            Color.black.opacity(0.2)

            VStack(alignment: .center, spacing: 16) {
                Image(systemName: "trash.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.red)
                    .frame(width: 40, height: 40)
                    .background(.red.opacity(0.12), in: Circle())

                VStack(spacing: 6) {
                    Text("Remove \(displayName(for: camera))?")
                        .font(.headline)

                    Text("This camera will be removed from Meerkat. This action can’t be undone.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    Button("Cancel") {
                        cameraPendingRemoval = nil
                    }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("cancel-camera-removal")

                    Button("Remove Camera", role: .destructive) {
                        cameraPendingRemoval = nil
                        remove(camera)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .accessibilityIdentifier("confirm-camera-removal")
                }
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .padding(20)
            .frame(width: 320)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .shadow(color: .black.opacity(0.18), radius: 20, y: 8)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("camera-removal-dialog")
        }
        .onExitCommand {
            cameraPendingRemoval = nil
        }
    }

    private func saveChanges() {
        let idsToPush = dirtyCameraIDs
        dirtyCameraIDs.removeAll()
        do {
            try Persistence.save(modelContext)
            if !idsToPush.isEmpty {
                syncController.pushCameras(ids: idsToPush)
            }
        } catch {
            dirtyCameraIDs.formUnion(idsToPush)
            saveErrorMessage = error.localizedDescription
        }
    }

    private func scheduleSave() {
        pendingSave?.cancel()
        pendingSave = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            pendingSave = nil
            saveChanges()
        }
    }

    private func flushPendingSave() {
        pendingSave?.cancel()
        pendingSave = nil
        saveChanges()
    }
}

private struct SettingsGroup<Content: View>: View {
    let title: String
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)

            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SettingsSurface<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                .fill.quaternary,
                in: ConcentricRectangle(corners: .concentric(minimum: 12))
            )
    }
}

private struct CameraRow: View {
    @Bindable var camera: Camera
    @ObservedObject var syncController: ICloudSyncController
    var onRemove: () -> Void
    var onDuplicate: () -> Void
    var onChange: () -> Void
    var onFlush: (Bool) -> Void
    @StateObject private var editor: CameraConfigurationEditor
    @FocusState private var addressFocused: Bool

    init(
        camera: Camera,
        syncController: ICloudSyncController,
        onRemove: @escaping () -> Void,
        onDuplicate: @escaping () -> Void,
        onChange: @escaping () -> Void,
        onFlush: @escaping (Bool) -> Void
    ) {
        self.camera = camera
        self.syncController = syncController
        self.onRemove = onRemove
        self.onDuplicate = onDuplicate
        self.onChange = onChange
        self.onFlush = onFlush
        _editor = StateObject(
            wrappedValue: CameraConfigurationEditor(
                camera: camera,
                credentialStore: syncController.credentialStore,
                synchronizesCredentials: { syncController.isActive }
            )
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            cameraHeader

            Divider()
                .padding(.bottom, 16)

            VStack(alignment: .leading, spacing: 16) {
                CameraField(
                    title: "Name",
                    detail: "Shown on the camera tile"
                ) {
                    TextField("Front door", text: $camera.name)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("\(camera.cameraID.uuidString)-name")
                }

                Divider()

                CameraField(
                    title: "Camera address",
                    detail: "Enter an IP address or a complete HTTPS or RTSP URL"
                ) {
                    if let endpointError = editor.endpointError {
                        Label(endpointError, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("\(camera.cameraID.uuidString)-error")
                    }

                    TextField("192.168.1.100", text: addressBinding)
                        .focused($addressFocused)
                        .onSubmit { addressFocused = false }
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("\(camera.cameraID.uuidString)-url")

                    if camera.requiresAddressChange == true {
                        Text("Change the address to add this camera to the grid")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Camera requires authentication", isOn: $editor.input.requiresAuthentication)
                        .toggleStyle(.checkbox)
                        .accessibilityIdentifier("\(camera.cameraID.uuidString)-auth")

                    if editor.input.requiresAuthentication {
                        HStack(alignment: .top, spacing: 10) {
                            CameraField(title: "Username") {
                                TextField("Username", text: $editor.input.username)
                                    .textFieldStyle(.roundedBorder)
                                    .accessibilityIdentifier("\(camera.cameraID.uuidString)-username")
                            }

                            CameraField(title: "Password") {
                                SecureField("Password", text: $editor.input.password)
                                    .textFieldStyle(.roundedBorder)
                                    .accessibilityIdentifier("\(camera.cameraID.uuidString)-password")
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(
            .fill.quaternary,
            in: ConcentricRectangle(corners: .concentric(minimum: 12))
        )
        .onChange(of: addressFocused) {
            if !addressFocused { editor.input.address = CameraInput(editor.input.address).address }
        }
        .onChange(of: camera.name) {
            onChange()
        }
        .onChange(of: camera.streamURLString) {
            onChange()
        }
        .onChange(of: camera.authenticationRequired) {
            onChange()
        }
        .onChange(of: camera.requiresAddressChange) {
            onChange()
        }
        .onChange(of: camera.isVisible) {
            onChange()
        }
        .onChange(of: camera.credentialVersion) {
            onChange()
        }
        .onChange(of: syncController.syncRevision) {
            editor.reloadFromCamera()
        }
        .onChange(of: syncController.isEnabled) {
            editor.reloadFromCamera()
        }
        .onDisappear {
            onFlush(editor.flush())
        }
    }

    private var cameraHeader: some View {
        HStack(spacing: 10) {
            Image(systemName: "video.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.tint)
                .frame(width: 30, height: 30)
                .background(.tint.opacity(0.12), in: Circle())

            VStack(alignment: .leading, spacing: 1) {
                Text(camera.name.isEmpty ? "New camera" : camera.name)
                    .font(.headline)
                    .lineLimit(1)
            }

            Spacer()

            Button {
                camera.isVisible.toggle()
            } label: {
                Image(systemName: camera.isVisible ? "eye" : "eye.slash")
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.borderless)
            .help(camera.isVisible ? "Hide camera" : "Show camera")
            .accessibilityLabel(camera.isVisible ? "Hide camera" : "Show camera")
            .accessibilityIdentifier("\(camera.cameraID.uuidString)-visibility")

            Button {
                editor.flush()
                onDuplicate()
            } label: {
                Image(systemName: "square.on.square")
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.borderless)
            .help("Duplicate camera")
            .accessibilityLabel("Duplicate camera")
            .accessibilityIdentifier("\(camera.cameraID.uuidString)-duplicate")

            Button(role: .destructive, action: onRemove) {
                Image(systemName: "trash")
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.red)
            .help("Remove camera")
            .accessibilityLabel("Remove camera")
            .accessibilityIdentifier("\(camera.cameraID.uuidString)-remove")
        }
        .padding(.bottom, 14)
    }

    private var addressBinding: Binding<String> {
        Binding(
            get: { editor.input.address },
            set: { address in
                var updated = editor.input
                updated.address = address
                updated.importCredentials()
                updated.address = address
                editor.input = updated
            }
        )
    }
}

private struct CameraField<Content: View>: View {
    let title: String
    var detail: String?
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.subheadline.weight(.medium))

                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SettingsFocusDismissal: NSViewRepresentable {
    func makeNSView(context: Context) -> FocusView { FocusView() }
    func updateNSView(_ nsView: FocusView, context: Context) {}

    final class FocusView: NSView {
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window else { return event }
                var hit = window.contentView?.hitTest(event.locationInWindow)
                while let view = hit {
                    if view is NSTextField || view is NSTextView { return event }
                    hit = view.superview
                }
                window.makeFirstResponder(nil)
                return event
            }
        }

        isolated deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}

#Preview("Empty Light") {
    SettingsSheet()
        .frame(width: 420, height: 360)
        .modelContainer(Persistence.preview(cameras: []))
        .preferredColorScheme(.light)
}

#Preview("Empty Dark") {
    SettingsSheet()
        .frame(width: 420, height: 360)
        .modelContainer(Persistence.preview(cameras: []))
        .preferredColorScheme(.dark)
}

#Preview("With Cameras") {
    SettingsSheet()
        .frame(width: 420, height: 620)
        .modelContainer(
            Persistence.preview(cameras: [
                ("Camera 1", "https://camera.test/1"),
                ("Camera 2", "https://camera.test/2"),
            ])
        )
        .preferredColorScheme(.light)
}
