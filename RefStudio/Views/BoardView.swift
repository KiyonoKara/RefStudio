import SwiftUI
import SwiftData
import UniformTypeIdentifiers

/// The board: references laid out in space, at whatever size you put them.
///
/// This is the product. A grid with a search field is something you *read*; a board is something
/// you *work on*, and working on references while drawing is why the app exists.
///
/// **Capture has no form and no modal.** Paste, pick, or drop and the reference is on the board.
/// The only sheet left in this view is the system file picker, which is unavoidable — but it is
/// one step from a toolbar button rather than a form to fill in afterwards.
///
/// **Coordinate model.** Board coordinates are independent of the screen. A placement's `x`/`y`
/// name a point in board space; the view maps board space to screen space with `zoom` and `pan`.
/// Zoom and pan are never written back, so the same board opens identically on a phone and a
/// tablet rather than showing whatever the last window happened to be looking at.
struct BoardView: View {
    @Bindable var board: Board

    @Environment(\.modelContext) private var modelContext
    @Environment(\.libraryStorage) private var storage
    @Environment(\.fetchCoordinator) private var fetchCoordinator

    @State private var zoom: Double = 1
    @State private var pan: CGSize = .zero
    @State private var panStart: CGSize = .zero
    @State private var zoomStart: Double = 1
    @State private var moving: MoveState?
    @State private var resizing: ResizeState?
    @State private var selection: Placement?
    @State private var viewSize: CGSize = .zero
    @State private var isPickingFiles = false
    @State private var problems: [String] = []

    /// Captures in flight, drawn on the canvas so the board never looks frozen while a fetch runs.
    @State private var pending: [PendingCapture] = []

    /// Pages that turned out not to be images. Offered as bookmarks rather than discarded.
    @State private var bookmarkOffers: [URL] = []

    @State private var isPaused = false
    @State private var coolingDownHost: String?

    /// The one coordinate space gestures are measured in. See `moveGesture`.
    private static let canvasSpace = "board"

    private var orderedPlacements: [Placement] {
        board.placements.sorted { $0.zIndex < $1.zIndex }
    }

    private var coordinator: CaptureCoordinator? {
        guard let storage else { return nil }
        return CaptureCoordinator(context: modelContext, storage: storage, board: board)
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                backdrop

                ForEach(orderedPlacements) { placement in
                    placementView(placement)
                }

                // Placeholders occupy the slot each capture will fill, so a slow fetch looks like
                // something arriving rather than nothing happening.
                ForEach(pending) { capture in
                    PendingPlaceholder(label: capture.label)
                        .frame(width: 240 * zoom)
                        .position(
                            x: capture.x * zoom + pan.width,
                            y: capture.y * zoom + pan.height
                        )
                }
            }
            .coordinateSpace(.named(Self.canvasSpace))
            .contentShape(Rectangle())
            .simultaneousGesture(zoomGesture)
            .onAppear {
                viewSize = proxy.size
                if pan == .zero { fit() }
            }
            .onChange(of: proxy.size) { _, newValue in viewSize = newValue }
        }
        .navigationTitle(board.name.isEmpty ? "Board" : board.name)
        .toolbar { toolbarContent }
        .fileImporter(
            isPresented: $isPickingFiles,
            allowedContentTypes: [.image],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls): problems = coordinator?.addFiles(urls) ?? []
            case .failure(let error): problems = [error.localizedDescription]
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            accept(urls)
            return true
        }
        .overlay(alignment: .top) { statusStrip }
        .overlay(alignment: .bottom) { feedbackBanner }
        .overlay(alignment: .bottom) { selectionBar }
        .overlay { emptyState }
        .task { isPaused = await fetchCoordinator?.paused ?? false }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button("Paste", systemImage: "doc.on.clipboard", action: paste)
        }
        ToolbarItem(placement: .primaryAction) {
            Button("Add Files", systemImage: "plus") { isPickingFiles = true }
        }
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button("Fit to Board") { fit() }
                Button("Actual Size") { zoom = 1; pan = .zero; zoomStart = 1; panStart = .zero }
            } label: {
                Label("View", systemImage: "arrow.up.left.and.arrow.down.right")
            }
        }
    }

    // MARK: - Pieces

    /// Catches drags that miss a placement, so empty space pans the board, and a tap on empty
    /// space clears the selection.
    private var backdrop: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture { selection = nil }
            .gesture(
                DragGesture()
                    .onChanged { value in
                        pan = CGSize(
                            width: panStart.width + value.translation.width,
                            height: panStart.height + value.translation.height
                        )
                    }
                    .onEnded { _ in panStart = pan }
            )
    }

    /// One placed image.
    ///
    /// Note the modifier order: `.position` comes **last**. It returns a view that fills the
    /// parent and places its child inside, so anything applied after it would overlay the whole
    /// board rather than the item.
    private func placementView(_ placement: Placement) -> some View {
        let isSelected = selection == placement

        // While a drag is live the item is drawn from the pending offset and the model is left
        // alone. Only the end of the drag writes.
        let move = moving?.placement === placement ? moving : nil
        let resize = resizing?.placement === placement ? resizing : nil
        let liveX = placement.x + (move?.dx ?? 0)
        let liveY = placement.y + (move?.dy ?? 0)
        let liveWidth = placement.width + (resize?.delta ?? 0)

        return PlacementContent(placement: placement, displayWidth: max(24, liveWidth * zoom))
            .frame(width: max(24, liveWidth * zoom))
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 3)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if isSelected && !placement.isLocked {
                    resizeHandle(for: placement)
                }
            }
            .gesture(moveGesture(for: placement))
            .onTapGesture { selection = placement }
            .contextMenu { contextMenu(for: placement) }
            .position(
                x: liveX * zoom + pan.width,
                y: liveY * zoom + pan.height
            )
    }

    private var zoomGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                zoom = min(6, max(0.05, zoomStart * value.magnification))
            }
            .onEnded { _ in zoomStart = zoom }
    }

    /// Drags one placement.
    ///
    /// Two things keep this smooth. The gesture measures against the board, not the item. An item
    /// that measures its own drag moves the ruler as it moves, which feeds the last frame back
    /// into the next one. And the offset stays in view state until the drag ends, so SwiftData
    /// is not re-rendering mid-gesture.
    private func moveGesture(for placement: Placement) -> some Gesture {
        DragGesture(coordinateSpace: .named(Self.canvasSpace))
            .onChanged { value in
                guard !placement.isLocked else { return }
                if moving?.placement !== placement {
                    moving = MoveState(placement: placement)
                    selection = placement
                }
                moving?.dx = value.translation.width / zoom
                moving?.dy = value.translation.height / zoom
            }
            .onEnded { _ in
                guard let state = moving, state.placement === placement else { return }
                placement.x += state.dx
                placement.y += state.dy
                moving = nil
                commitDrag()
            }
    }

    private func commitDrag() {
        board.updatedAt = Date()
        save()
    }

    /// Dragging the corner changes width only. Height follows the image's aspect ratio, so the
    /// picture cannot be squashed. The handle is 24 points across because fingers are not 16.
    private func resizeHandle(for placement: Placement) -> some View {
        Circle()
            .fill(Color.accentColor)
            .frame(width: 24, height: 24)
            .overlay { Circle().strokeBorder(.background, lineWidth: 2) }
            .offset(x: 12, y: 12)
            .contentShape(Circle().size(width: 44, height: 44))
            .gesture(
                DragGesture(coordinateSpace: .named(Self.canvasSpace))
                    .onChanged { value in
                        if resizing?.placement !== placement {
                            resizing = ResizeState(placement: placement)
                        }
                        resizing?.delta = value.translation.width / zoom
                    }
                    .onEnded { _ in
                        guard let state = resizing, state.placement === placement else { return }
                        placement.width = max(48, placement.width + state.delta)
                        resizing = nil
                        commitDrag()
                    }
            )
    }

    @ViewBuilder
    private func contextMenu(for placement: Placement) -> some View {
        Button(placement.isLocked ? "Unlock" : "Lock",
               systemImage: placement.isLocked ? "lock.open" : "lock") {
            placement.isLocked.toggle()
            save()
        }
        Button("Bring to Front", systemImage: "square.3.layers.3d.top.filled") {
            placement.zIndex = (board.placements.map(\.zIndex).max() ?? 0) + 1
            save()
        }
        Button("Send to Back", systemImage: "square.3.layers.3d.bottom.filled") {
            placement.zIndex = (board.placements.map(\.zIndex).min() ?? 0) - 1
            save()
        }
        Divider()
        Button("Remove from Board", systemImage: "trash", role: .destructive) {
            remove(placement)
        }
    }

    /// A floating bar rather than more toolbar buttons — the toolbar was already crowded, and
    /// these actions only exist while something is selected.
    @ViewBuilder
    private var selectionBar: some View {
        if let placement = selection {
            HStack(spacing: 4) {
                Button {
                    placement.isLocked.toggle()
                    save()
                } label: {
                    Label(placement.isLocked ? "Unlock" : "Lock",
                          systemImage: placement.isLocked ? "lock.open" : "lock")
                }

                Button {
                    placement.zIndex = (board.placements.map(\.zIndex).max() ?? 0) + 1
                    save()
                } label: {
                    Label("Front", systemImage: "square.3.layers.3d.top.filled")
                }

                Button(role: .destructive) {
                    remove(placement)
                } label: {
                    Label("Remove", systemImage: "trash")
                }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.bordered)
            .padding(8)
            .background(.regularMaterial, in: Capsule())
            .padding(.bottom, 16)
        }
    }

    /// Paused and cooling-down state, shown rather than left implicit — a board that has quietly
    /// stopped fetching looks broken.
    @ViewBuilder
    private var statusStrip: some View {
        if isPaused || coolingDownHost != nil {
            HStack(spacing: 10) {
                if isPaused {
                    Label("Downloads paused", systemImage: "pause.circle")
                    Button("Resume") { setPaused(false) }
                } else if let host = coolingDownHost {
                    Label("Slowing down for \(host)", systemImage: "hourglass")
                }
            }
            .font(.caption)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.regularMaterial, in: Capsule())
            .padding(.top, 8)
        }
    }

    /// Everything that needs an answer: what went wrong, and the pages we can rescue.
    @ViewBuilder
    private var feedbackBanner: some View {
        if !problems.isEmpty || !bookmarkOffers.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(problems, id: \.self) { problem in
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                }

                ForEach(bookmarkOffers, id: \.self) { page in
                    HStack(spacing: 8) {
                        Label("That's a web page, not an image.", systemImage: "safari")
                            .font(.caption)
                        Spacer(minLength: 8)
                        // A dead end becomes a way forward: the address is still worth keeping.
                        Button("Save Bookmark") { saveBookmark(page) }
                            .font(.caption)
                    }
                }
            }
            .padding(10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 16)
            .padding(.bottom, selection == nil ? 16 : 72)
            .onTapGesture { problems = []; bookmarkOffers = [] }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if board.placements.isEmpty {
            ContentUnavailableView {
                Label("Empty Board", systemImage: "photo.on.rectangle.angled")
            } description: {
                Text("Drop images here, paste, or add files.")
            } actions: {
                Button("Add Files") { isPickingFiles = true }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    // MARK: - Actions

    /// Removes the placement only.
    ///
    /// The resource and its file stay in the library. That is the invariant the whole
    /// resource/placement split exists to protect, and it is covered by a test.
    private func remove(_ placement: Placement) {
        if selection == placement { selection = nil }
        modelContext.delete(placement)
        save()
    }

    private func save() {
        try? modelContext.save()
    }

    private func setPaused(_ value: Bool) {
        isPaused = value
        Task { await fetchCoordinator?.setPaused(value) }
    }

    // MARK: - Capture

    /// One button for whatever the clipboard holds. An image is imported; a link is fetched.
    ///
    /// Deciding here rather than asking the user to choose is the difference between "paste
    /// anything" and "paste the right kind of thing".
    private func paste() {
        switch CaptureCoordinator.readClipboard() {
        case .image(let data):
            if let problem = coordinator?.addImageData(data) { problems = [problem] }
        case .files(let urls):
            accept(urls)
        case .text(let text):
            captureRemote(text)
        case .empty:
            problems = ["The clipboard has nothing to paste."]
        }
    }

    /// Files the user chose or dropped. Local files are imported; web addresses are fetched.
    private func accept(_ urls: [URL]) {
        let local = urls.filter(\.isFileURL)
        let remote = urls.filter { $0.scheme == "http" || $0.scheme == "https" }

        if !local.isEmpty { problems = coordinator?.addFiles(local) ?? [] }
        for url in remote { captureRemote(url.absoluteString) }
    }

    private func captureRemote(_ text: String) {
        guard let storage, let fetchCoordinator else { return }
        guard let url = RemoteImageFetcher.parse(text) else {
            problems = ["That doesn't look like a web address."]
            return
        }

        let slot = CaptureCoordinator.slot(forIndex: board.placements.count + pending.count)
        let placeholder = PendingCapture(label: url.host ?? "image", x: slot.x, y: slot.y)
        pending.append(placeholder)

        Task {
            let fetcher = RemoteImageFetcher(storage: storage, coordinator: fetchCoordinator)
            let outcome = await fetcher.fetch(url)
            pending.removeAll { $0.id == placeholder.id }
            apply(outcome)
        }
    }

    private func apply(_ outcome: RemoteImageFetcher.Outcome) {
        switch outcome {
        case .imported(let imported):
            // `AttachmentStore` already validated and stored the file; this only records it.
            coordinator?.add(imported)
            coolingDownHost = nil

        case .looksLikeWebPage(let finalURL):
            bookmarkOffers.append(finalURL)

        case .rateLimited(let host):
            coolingDownHost = host

        case .rejected(let rejection):
            problems = [rejection.message]

        case .failed(let message):
            problems = [message]
        }
    }

    /// Keeps the address as a resource with no image attached.
    ///
    /// The library already models "something you saved that isn't a picture", so rescuing a page
    /// needs no new type — and a dead end becomes something you keep.
    private func saveBookmark(_ page: URL) {
        let resource = Resource(title: page.host ?? "Bookmark", sourceURL: page.absoluteString)
        modelContext.insert(resource)

        let slot = CaptureCoordinator.slot(forIndex: board.placements.count)
        modelContext.insert(Placement(
            x: slot.x, y: slot.y, width: 240,
            zIndex: board.placements.count,
            resource: resource, board: board
        ))

        bookmarkOffers.removeAll { $0 == page }
        save()
    }

    /// Scales and centres the arrangement. Half-width is used for both axes as an upper bound on
    /// the item's extent, which keeps the estimate simple at the cost of a little extra margin on
    /// very tall images.
    private func fit() {
        guard !board.placements.isEmpty, viewSize.width > 0, viewSize.height > 0 else {
            zoom = 1
            pan = .zero
            zoomStart = 1
            panStart = .zero
            return
        }

        let halfExtents = board.placements.map { $0.width / 2 }
        let minX = zip(board.placements, halfExtents).map { $0.x - $1 }.min() ?? 0
        let maxX = zip(board.placements, halfExtents).map { $0.x + $1 }.max() ?? 0
        let minY = zip(board.placements, halfExtents).map { $0.y - $1 }.min() ?? 0
        let maxY = zip(board.placements, halfExtents).map { $0.y + $1 }.max() ?? 0

        let contentWidth = max(maxX - minX, 1)
        let contentHeight = max(maxY - minY, 1)

        zoom = min(2, min(viewSize.width / contentWidth, viewSize.height / contentHeight) * 0.9)
        pan = CGSize(
            width: viewSize.width / 2 - (minX + maxX) / 2 * zoom,
            height: viewSize.height / 2 - (minY + maxY) / 2 * zoom
        )
        zoomStart = zoom
        panStart = pan
    }
}

/// Live drag offsets. Kept out of the model so a drag writes once, at the end.
private struct MoveState {
    let placement: Placement
    var dx: Double = 0
    var dy: Double = 0
}

private struct ResizeState {
    let placement: Placement
    var delta: Double = 0
}

/// A capture in flight, drawn at the slot it will occupy.
private struct PendingCapture: Identifiable {
    let id = UUID()
    let label: String
    let x: Double
    let y: Double
}

/// The placeholder shown while a remote image is being fetched.
private struct PendingPlaceholder: View {
    let label: String

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 3).fill(.quaternary)
            VStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// One image on the board.
///
/// Aspect ratio comes from the attachment's stored pixel dimensions rather than the decoded
/// image, so the layout is correct *before* the picture loads and cannot jump when it does.
private struct PlacementContent: View {
    let placement: Placement
    /// How wide this is drawn, in points. The image uses it to pick its own resolution.
    let displayWidth: CGFloat

    var body: some View {
        StoredImage(attachment: attachment, displayWidth: displayWidth) {
            MissingImagePlaceholder()
        }
        .aspectRatio(aspectRatio, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 3))
        // A locked item has to be recognisable without selecting it. Otherwise you cannot tell
        // why something will not move, and you unlock the wrong thing by accident.
        .overlay(alignment: .topTrailing) {
            if placement.isLocked {
                Image(systemName: "lock.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(5)
                    .background(.thinMaterial, in: Circle())
                    .padding(4)
            }
        }
    }

    private var attachment: Attachment? { placement.resource?.attachments.first }

    private var aspectRatio: Double {
        guard let attachment, attachment.pixelHeight > 0 else { return 1 }
        return Double(attachment.pixelWidth) / Double(attachment.pixelHeight)
    }
}
