import SwiftUI

/// Browse and export Voice Memos recordings from a backup, or export them
/// straight from a connected iPhone.
struct VoiceMemosView: View {

    @EnvironmentObject var backupVM: BackupViewModel
    @EnvironmentObject var deviceVM: DeviceViewModel
    @EnvironmentObject var vm: VoiceMemosViewModel
    @State private var confirmsDeviceExport = false

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            if vm.unfinishedExport != nil, vm.activity == .idle { unfinishedBanner }
            content
        }
        .onAppear {
            vm.load(backupVM.selectedBackup)
            vm.findUnfinishedExport()
        }
        .onChange(of: backupVM.selectedBackup?.id) { _, _ in vm.load(backupVM.selectedBackup) }
        .alert("Voice Memos", isPresented: showsExportMessage) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: vm.exportMessage ?? "")
        }
        .alert("Export voice memos from iPhone?", isPresented: $confirmsDeviceExport) {
            Button("Cancel", role: .cancel) {}
            Button("Choose Folder...") { exportFromDevice() }
        } message: {
            Text("iOS sends a complete backup, so this can take as long as one. Phosphor keeps only the recordings, so it needs little disk space, and deletes the temporary data afterwards. Any unfinished export is discarded. Keep the iPhone connected and enter its passcode if asked.")
        }
        .sheet(isPresented: asksForPassword) {
            VoiceMemosPasswordSheet()
                .environmentObject(vm)
        }
    }

    /// Closed only through the sheet's own buttons, which answer the request.
    private var asksForPassword: Binding<Bool> {
        Binding(get: { vm.activity == .waitingForPassword }, set: { _ in })
    }

    private var showsExportMessage: Binding<Bool> {
        Binding(
            get: { vm.exportMessage != nil },
            set: { if !$0 { vm.exportMessage = nil } }
        )
    }

    private var unfinishedBanner: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Label(
                    "The last export from the iPhone did not finish, but its data was received. You can export it now without connecting the iPhone.",
                    systemImage: "tray.full"
                )
                .font(.system(size: 12))
                Spacer()
                Button("Discard", role: .destructive) { vm.discardUnfinishedExport() }
                Button("Finish Export...") {
                    if let url = chooseFolder() { vm.resumeUnfinishedExport(to: url) }
                }
                .buttonStyle(.borderedProminent)
                .tint(.brandAccent)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            Divider()
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 14) {
            GradientIconTile(systemName: "waveform", color: .red, size: 40, iconSize: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text("Voice Memos")
                    .font(.title2.weight(.semibold))
                Text("\(vm.library.memos.count) recordings")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if vm.activity != .idle {
                activityIndicator
                Button("Cancel") { vm.cancelExport() }
            } else {
                Button {
                    confirmsDeviceExport = true
                } label: {
                    Label("Export from iPhone...", systemImage: "iphone")
                }
                .buttonStyle(.bordered)
                .disabled(deviceVM.selectedDevice == nil)
                .help("Export all voice memos from the connected iPhone without a saved backup")
            }
            if vm.activity == .idle, !vm.library.memos.isEmpty {
                if !vm.selection.isEmpty {
                    Button("Export Selected (\(vm.selection.count))") { export(vm.selectedMemos) }
                        .buttonStyle(.bordered)
                }
                Button("Export All (\(vm.library.memos.count))") { export(vm.library.memos) }
                    .buttonStyle(.borderedProminent)
                    .tint(.brandAccent)
            }
        }
        .padding(20)
    }

    @ViewBuilder
    private var activityIndicator: some View {
        switch vm.activity {
        case .readingDevice(let percent) where percent > 0:
            Text(verbatim: "\(Int(percent * 100))%")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
            ProgressView(value: min(percent, 1))
                .frame(width: 140)
        case .exporting(let done, let total) where total > 0:
            ProgressView(value: Double(min(done, total)), total: Double(total))
                .frame(width: 140)
        case .readingDevice:
            Text("Waiting for iPhone...")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            ProgressView().controlSize(.small)
        default:
            ProgressView().controlSize(.small)
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if vm.isLoading {
            LoadingOverlay(message: "Loading voice memos...")
        } else if let error = vm.loadError {
            EmptyStateView(icon: "waveform", title: "Voice Memos Unavailable", subtitle: error)
        } else if vm.library.memos.isEmpty {
            EmptyStateView(
                icon: "waveform",
                title: backupVM.selectedBackup == nil ? "No Backup Selected" : "No Voice Memos Found",
                subtitle: backupVM.selectedBackup == nil || vm.library.missingAudioCount == 0
                    ? "Select a backup to export its voice memos."
                    : "This backup lists voice memos but does not contain their audio. They may be stored only in iCloud."
            )
        } else {
            if vm.library.missingAudioCount > 0 {
                Label(
                    "\(vm.library.missingAudioCount) recordings are listed without audio in this backup. They may be stored only in iCloud.",
                    systemImage: "icloud"
                )
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                Divider()
            }
            List(vm.library.memos, selection: $vm.selection) { memo in
                row(memo)
            }
            .listStyle(.inset)
        }
    }

    private func row(_ memo: VoiceMemo) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform")
                .font(.system(size: 14))
                .foregroundStyle(.red)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: memo.title)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Text(verbatim: [memo.date?.shortString, memo.folder].compactMap { $0 }.joined(separator: " - "))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            if let duration = memo.durationString {
                Text(verbatim: duration)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Text(verbatim: memo.size.formattedFileSize)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
    }

    // MARK: - Actions

    private func export(_ memos: [VoiceMemo]) {
        if let url = chooseFolder() { vm.export(memos, to: url) }
    }

    private func exportFromDevice() {
        guard let udid = deviceVM.selectedDevice?.id, let url = chooseFolder() else { return }
        vm.exportFromDevice(udid: udid, to: url)
    }

    private func chooseFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Export Here"
        return panel.runModal() == .OK ? panel.url : nil
    }
}

/// Backup password for an iPhone that encrypts its backups.
private struct VoiceMemosPasswordSheet: View {

    @EnvironmentObject var vm: VoiceMemosViewModel
    @State private var password = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Backup password")
                .font(.headline)
            Text("This iPhone encrypts its backups. Enter the backup password to export the recordings. It is not saved.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            SecureField("Backup password", text: $password)
                .textFieldStyle(.roundedBorder)
                .onSubmit(submit)
            if let error = vm.passwordError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { vm.cancelExport() }
                    .keyboardShortcut(.cancelAction)
                Button("Unlock", action: submit)
                    .buttonStyle(.borderedProminent)
                    .tint(.brandAccent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(password.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 400)
        .interactiveDismissDisabled()
    }

    private func submit() {
        guard !password.isEmpty else { return }
        vm.submitPassword(password)
    }
}
