import SwiftUI

struct PhotoBrowserView: View {
    @EnvironmentObject var deviceVM: DeviceViewModel
    @EnvironmentObject var backupVM: BackupViewModel
    @State private var mode: SourceMode = .device
    @State private var grid = true
    @State private var extracting = false

    enum SourceMode: String, CaseIterable {
        case device = "From Device"
        case backup = "From Backup"
    }

    private var source: PhotoViewModel.Source? {
        switch mode {
        case .device: return deviceVM.selectedDevice.map { .device($0.id) }
        case .backup: return backupVM.selectedBackup.map { .backup($0.path, $0.lastBackupDate) }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header.disabled(extracting)
            Divider()
            if let source {
                PhotoSourceView(source: source, grid: grid, extracting: $extracting)
                    .id(source)
            } else if mode == .device {
                EmptyStateView(
                    icon: "iphone", title: "No Device Connected",
                    subtitle: "Connect your device via USB or browse a local backup.",
                    action: { mode = .backup }, actionLabel: "From Backup"
                )
            } else if let latest = backupVM.backups.first {
                EmptyStateView(
                    icon: "externaldrive", title: "No Backup Selected",
                    subtitle: "Select a backup to browse Camera Roll photos and videos.",
                    action: { backupVM.openBackupBrowser(latest) }, actionLabel: "Use Latest Backup"
                )
            } else {
                EmptyStateView(
                    icon: "externaldrive", title: "No Backups Found",
                    subtitle: "Create a backup first, or switch to 'From Device' to browse photos directly.",
                    action: { mode = .device }, actionLabel: "From Device"
                )
            }
        }
        .onAppear {
            if deviceVM.selectedDevice == nil && backupVM.selectedBackup != nil { mode = .backup }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            GradientIconTile(systemName: "photo.on.rectangle.angled", color: .orange, size: 40, iconSize: 19)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Photos & Videos")
                    .font(.title2.weight(.semibold))
                if mode == .backup && !backupVM.backups.isEmpty {
                    backupPicker
                } else if mode == .device, let device = deviceVM.selectedDevice {
                    Text(device.name).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            Picker("Source", selection: $mode) {
                ForEach(SourceMode.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Picker("View", selection: $grid) {
                Label("Grid", systemImage: "square.grid.2x2").tag(true)
                Label("List", systemImage: "list.bullet").tag(false)
            }
            .labelStyle(.iconOnly)
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    private var backupPicker: some View {
        Menu {
            ForEach(backupVM.backups) { backup in
                Button {
                    backupVM.openBackupBrowser(backup)
                } label: {
                    Label(
                        "\(backup.deviceIdentityLabel) • \(backup.dateString)",
                        systemImage: backup.isEncrypted ? "lock.fill" : "externaldrive"
                    )
                }
            }
        } label: {
            if let backup = backupVM.selectedBackup {
                Text("\(backup.deviceName) • \(backup.dateString)")
            } else {
                Text("Choose Backup")
            }
        }
        .menuStyle(.borderlessButton)
        .font(.subheadline)
        .frame(maxWidth: 310, alignment: .leading)
    }
}

private struct PhotoSourceView: View {
    let source: PhotoViewModel.Source
    let grid: Bool
    @Binding var extracting: Bool
    @StateObject private var model = PhotoViewModel()
    @State private var attempt = 0

    private var scanning: String {
        switch source {
        case .backup: return "Scanning Camera Roll from backup..."
        case .device: return "Scanning Camera Roll from device..."
        }
    }

    var body: some View {
        Group {
            if model.isLoading {
                LoadingOverlay(message: scanning)
            } else if model.items.isEmpty {
                EmptyStateView(
                    icon: model.loadError == nil ? "photo.on.rectangle.angled" : "exclamationmark.triangle",
                    title: model.loadError == nil ? "No Photos Found" : "Could not load photos",
                    subtitle: model.loadError ?? "No photos or videos were found in this Camera Roll.",
                    action: { attempt += 1 }, actionLabel: "Scan Again"
                )
            } else {
                VStack(spacing: 0) {
                    if let warning = model.loadError {
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                            .padding(.top, 8)
                    }
                    PhotoGallery(items: model.items, library: model.library, grid: grid,
                                 remote: model.isRemote, extract: extract)
                        .disabled(extracting)
                    if extracting { PhotoProgress(extractor: model.extractor) }
                }
            }
        }
        .task(id: attempt) { await model.load(source) }
        .onDisappear { model.close() }
        .alert("Photos", isPresented: Binding(
            get: { model.alertMessage != nil },
            set: { if !$0 { model.alertMessage = nil } }
        )) {
            Button("OK") {}
        } message: {
            Text(model.alertMessage ?? "")
        }
    }

    private func extract(_ items: [MediaItem]) {
        guard !items.isEmpty, !extracting else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Extract Here")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        extracting = true
        Task {
            await model.extract(items, source: source, to: url)
            extracting = false
        }
    }
}

private struct PhotoProgress: View {
    @ObservedObject var extractor: PhotoExtractor

    var body: some View {
        ProgressView(value: extractor.extractionProgress)
            .accessibilityLabel("Extract")
            .padding([.horizontal, .bottom], 16)
    }
}
