import SwiftUI
import SwiftData

/// The boards you have. Tapping one opens it.
///
/// Boards come before everything else in the sidebar because the board is the product. The
/// library is where material comes *from*, not where the work happens.
struct BoardListView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Board.createdAt) private var boards: [Board]

    var body: some View {
        List {
            ForEach(boards) { board in
                NavigationLink(value: board) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(board.name.isEmpty ? "Board" : board.name)
                        Text(countLabel(for: board))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("Boards")
        .navigationDestination(for: Board.self) { board in
            BoardView(board: board)
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("New Board", systemImage: "plus", action: addBoard)
            }
        }
        .overlay {
            if boards.isEmpty {
                ContentUnavailableView {
                    Label("No Boards", systemImage: "square.on.square")
                } description: {
                    Text("A board is where you arrange references.")
                } actions: {
                    Button("New Board", action: addBoard)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .task { createFirstBoardIfNeeded() }
    }

    private func countLabel(for board: Board) -> String {
        let count = board.placements.count
        return count == 1 ? "1 reference" : "\(count) references"
    }

    private func addBoard() {
        modelContext.insert(Board(name: "Untitled Board"))
        try? modelContext.save()
    }

    /// One board exists from the first launch.
    ///
    /// The board is the product, so requiring a setup step before anything can be added is
    /// friction that buys nothing. This is also where the earlier shape went wrong — a library
    /// you had to browse before you could arrange anything.
    private func createFirstBoardIfNeeded() {
        guard boards.isEmpty else { return }
        addBoard()
    }
}
