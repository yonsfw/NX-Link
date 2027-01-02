import SwiftUI
import Combine
import Photos

@MainActor
final class NXModel: ObservableObject {
    @Published var photos: [NXPhoto] = []
    @Published var selected = Set<UUID>()
    @Published var saved = Set<UUID>()
    @Published var progress: [UUID: Double] = [:]
    @Published var status = "Not connected"
    @Published var busy = false
    @Published var saving = false

    private let camera = CameraClient()

    /// Addresses of photos already saved to Photos. Kept between launches, so "Save New" skips them.
    private var savedKeys: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "savedKeys") ?? [])

    private func key(_ photo: NXPhoto) -> String { "\(photo.fullURL)" }

    private func markSaved(_ photo: NXPhoto) {
        savedKeys.insert(key(photo))
        UserDefaults.standard.set(Array(savedKeys), forKey: "savedKeys")
    }

    func connect() {
        Task {
            busy = true
            defer { busy = false }
            do {
                status = "Connecting…"
                photos = try await camera.listPhotos()
                selected = []
                saved = Set(photos.filter { savedKeys.contains(key($0)) }.map(\.id))
                progress = [:]
                status = "\(photos.count) items on camera, \(allSelectable.count) not saved yet"
            } catch {
                status = error.localizedDescription
            }
        }
    }

    func saveSelected() {
        let chosen = photos.filter { selected.contains($0.id) && !saved.contains($0.id) }
        guard !chosen.isEmpty else { return }
        Task {
            saving = true
            defer { saving = false }
            let auth = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard auth == .authorized || auth == .limited else {
                status = "Allow Photos access in Settings to save."
                return
            }
            var count = 0
            for photo in chosen {
                progress[photo.id] = 0
                do {
                    let id = photo.id
                    try await camera.saveToPhotos(photo) { [weak self] fraction in
                        Task { @MainActor in self?.progress[id] = fraction }
                    }
                    progress[photo.id] = nil
                    saved.insert(photo.id)
                    markSaved(photo)
                    selected.remove(photo.id)
                    count += 1
                    status = "Saved \(count) of \(chosen.count)"
                } catch {
                    progress[photo.id] = nil
                    status = "Stopped at \(photo.name): \(error.localizedDescription)"
                    return
                }
            }
            status = "Saved \(count) to Photos"
        }
    }

    /// Selects every photo that isn't saved yet, then saves them.
    func saveNew() {
        guard !allSelectable.isEmpty else {
            status = "Nothing new to save."
            return
        }
        selected = Set(allSelectable.map(\.id))
        saveSelected()
    }

    /// Photos and videos that aren't saved yet.
    var allSelectable: [NXPhoto] { photos.filter { !saved.contains($0.id) } }

    func selectAll() {
        let pending = allSelectable
        if pending.allSatisfy({ selected.contains($0.id) }) {
            selected = []
        } else {
            selected = Set(pending.map(\.id))
        }
    }

    func toggle(_ photo: NXPhoto) {
        guard !saved.contains(photo.id) else { return }
        if selected.contains(photo.id) { selected.remove(photo.id) } else { selected.insert(photo.id) }
    }
}

struct ContentView: View {
    @StateObject private var model = NXModel()

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 3)

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Text(model.status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(8)

                ScrollView {
                    LazyVGrid(columns: columns, spacing: 4) {
                        ForEach(model.photos) { photo in
                            ThumbCell(photo: photo,
                                      selected: model.selected.contains(photo.id),
                                      saved: model.saved.contains(photo.id),
                                      progress: model.progress[photo.id])
                                .onTapGesture { model.toggle(photo) }
                        }
                    }
                    .padding(4)
                }
            }
            .navigationTitle("NX Link")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Connect", action: model.connect)
                        .disabled(model.busy || model.saving)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save \(model.selected.count)", action: model.saveSelected)
                        .disabled(model.busy || model.saving || model.selected.isEmpty)
                }
                ToolbarItem(placement: .bottomBar) {
                    Button("Save New", action: model.saveNew)
                        .disabled(model.busy || model.saving || model.allSelectable.isEmpty)
                }
                ToolbarItem(placement: .bottomBar) {
                    let everythingSelected = model.allSelectable.allSatisfy { model.selected.contains($0.id) }
                    Button(everythingSelected ? "Clear" : "Select All", action: model.selectAll)
                        .disabled(model.busy || model.saving || model.photos.isEmpty)
                }
            }
            .overlay {
                if model.busy { ProgressView().controlSize(.large) }
            }
        }
    }
}

struct ThumbCell: View {
    let photo: NXPhoto
    let selected: Bool
    let saved: Bool
    let progress: Double?

    var body: some View {
        ZStack(alignment: .topTrailing) {
            // A square base, with the photo cropped to fill it.
            Color.clear
                .overlay {
                    AsyncImage(url: photo.thumbURL) { image in
                        image.resizable().scaledToFill().rotationEffect(.degrees(photo.isVideo ? 0 : -90))
                    } placeholder: {
                        Rectangle().fill(.gray.opacity(0.2))
                    }
                }
                .clipped()
                .opacity(saved || progress != nil ? 0.4 : 1)

            if photo.isVideo {
                Image(systemName: "video.fill")
                    .padding(4)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }

            if !saved && progress == nil {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .padding(4)
                    .foregroundStyle(selected ? .blue : .white)
            }

            if let progress {
                VStack(spacing: 4) {
                    ProgressView(value: progress)
                        .frame(width: 70)
                    Text("\(Int(progress * 100))%")
                        .font(.caption2)
                        .foregroundStyle(.white)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if saved {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.green)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay {
            if selected && !saved {
                RoundedRectangle(cornerRadius: 6).strokeBorder(.blue, lineWidth: 3)
            }
        }
    }
}
