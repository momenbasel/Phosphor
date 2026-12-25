import SwiftUI

struct PhotoGallery: View {
    let items: [MediaItem]
    let library: PhotoLibrary
    let grid: Bool
    let remote: Bool
    let extract: ([MediaItem]) -> Void

    @State private var query = PhotoQuery()
    @State private var results: PhotoQuery.Results?
    @State private var selection: Set<String> = []

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            if let results {
                if results.items.isEmpty {
                    EmptyStateView(
                        icon: "magnifyingglass", title: "No matching media",
                        subtitle: "Try a different file name or media type.",
                        action: { query = PhotoQuery(sort: query.sort) }, actionLabel: "Clear Filters"
                    )
                } else {
                    Group {
                        if grid { gridView(results.items) }
                        else { listView(results.items) }
                    }
                    .id(results.query)
                    .disabled(results.query != query)
                }
                Divider()
                actions(results)
                    .disabled(results.query != query)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: query) { await refresh(query) }
    }

    private func refresh(_ request: PhotoQuery) async {
        do {
            if request.search != results?.query.search && !request.search.isEmpty {
                try await Task.sleep(for: .milliseconds(150))
            }
            let matches = try await request.results(in: items)
            guard !Task.isCancelled, request == query else { return }
            if !selection.isEmpty { selection.formIntersection(matches.items.lazy.map(\.id)) }
            results = matches
        } catch is CancellationError {
            return
        } catch {
            assertionFailure(error.localizedDescription)
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { filter; search; sort }
                VStack(alignment: .leading, spacing: 8) {
                    ViewThatFits(in: .horizontal) {
                        filter
                        typePicker.pickerStyle(.menu)
                    }
                    HStack { search; sort }
                }
            }
            if remote {
                Label("Open a backup for previews and file sizes. Device originals download only on extraction.",
                      systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var typePicker: some View {
        Picker("Media Type", selection: $query.filter) {
            ForEach(PhotoQuery.Filter.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
        }
    }

    private var filter: some View {
        typePicker.pickerStyle(.segmented).labelsHidden().fixedSize()
    }

    private var search: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Search filenames", text: $query.search)
                .textFieldStyle(.plain)
            if !query.search.isEmpty {
                Button { query.search = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear Search")
            }
        }
        .frame(minWidth: 125)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
    }

    private var sort: some View {
        Picker("Sort", selection: $query.sort) {
            ForEach(PhotoQuery.Sort.allCases.filter { !remote || !$0.requiresSize }, id: \.self) { order in
                Text(LocalizedStringKey(order.rawValue)).tag(order)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .fixedSize()
    }

    private func gridView(_ matches: [MediaItem]) -> some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 135, maximum: 200), spacing: 14)], spacing: 18) {
                ForEach(matches) { item in
                    let selected = selection.contains(item.id)
                    Button {
                        if selected { selection.remove(item.id) }
                        else { selection.insert(item.id) }
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            PhotoThumbnail(item: item, library: library)
                                .frame(height: 116)
                                .overlay {
                                    if selected {
                                        RoundedRectangle(cornerRadius: 9)
                                            .strokeBorder(Color.brandAccent, lineWidth: 3)
                                    }
                                }
                                .overlay(alignment: .topLeading) {
                                    if selected {
                                        Image(systemName: "checkmark.circle.fill")
                                            .font(.title3)
                                            .foregroundStyle(.white, Color.brandAccent)
                                            .padding(7)
                                    }
                                }
                                .overlay(alignment: .bottomTrailing) { badge(item) }
                            Text(item.filename)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(item.filename))
                    .accessibilityValue(item.size > 0 ? item.sizeString : item.fileExtension.uppercased())
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(18)
        }
    }

    private func badge(_ item: MediaItem) -> some View {
        HStack(spacing: 4) {
            if item.mediaType == .video { Image(systemName: "play.fill") }
            Text(item.fileExtension.uppercased())
            if item.size > 0 { Text(item.sizeString).monospacedDigit() }
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.white)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 5))
        .padding(7)
    }

    private func listView(_ matches: [MediaItem]) -> some View {
        List(matches, selection: $selection) { item in
            HStack(spacing: 12) {
                PhotoThumbnail(item: item, library: library)
                    .frame(width: 56, height: 44)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.filename).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    Text(item.modified?.shortString ?? item.relativePath)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(item.fileExtension.uppercased()).font(.caption).foregroundStyle(.secondary)
                if !remote {
                    Text(item.size > 0 ? item.sizeString : String(localized: "Unavailable"))
                        .monospacedDigit()
                        .frame(minWidth: 80, alignment: .trailing)
                }
            }
            .padding(.vertical, 3)
            .tag(item.id)
        }
        .listStyle(.inset)
    }

    private func actions(_ results: PhotoQuery.Results) -> some View {
        HStack(spacing: 12) {
            Text("\(results.items.count) of \(items.count)")
            if let bytes = results.bytes, bytes > 0 {
                Text(bytes.formattedFileSize).foregroundStyle(.secondary)
            }
            Spacer()
            if !results.items.isEmpty {
                if selection.isEmpty {
                    Button("Select All") { selection = Set(results.items.map(\.id)) }
                } else {
                    Button("Deselect All") { selection.removeAll() }
                }
                Button {
                    extract(results.extractionItems(selection: selection))
                } label: {
                    Label {
                        if !selection.isEmpty {
                            Text("Extract Selected (\(selection.count))")
                        } else if results.items.count == items.count {
                            Text("Extract All (\(results.items.count))")
                        } else {
                            Text("Extract Results (\(results.items.count))")
                        }
                    } icon: {
                        Image(systemName: "square.and.arrow.down")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.brandAccent)
            }
        }
        .monospacedDigit()
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }
}

private struct PhotoThumbnail: View {
    let item: MediaItem
    let library: PhotoLibrary
    @State private var image: CGImage?

    var body: some View {
        RoundedRectangle(cornerRadius: 9)
            .fill(.quaternary)
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: item.mediaType.sfSymbol)
                        .font(.title2)
                        .foregroundStyle(.secondary)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .accessibilityHidden(true)
            .task(id: item.id) {
                image = nil
                let preview = await library.thumbnail(for: item)
                if !Task.isCancelled { image = preview }
            }
            .onDisappear { image = nil }
    }
}
