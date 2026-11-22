import Foundation
import FreeFuseBackend
import MediaLibrary

/// Top-level tabs in TV mode.
enum TVTab: String, CaseIterable, Identifiable {
    case search, home, movies, shows, watchlist, favorites, settings
    var id: String { rawValue }
    var title: String {
        switch self {
        case .search: "搜索"
        case .home: "主页"
        case .movies: "电影"
        case .shows: "电视节目"
        case .watchlist: "稍后观看"
        case .favorites: "收藏"
        case .settings: "设置"
        }
    }
    var symbol: String? { self == .search ? "magnifyingglass" : self == .settings ? "gearshape" : nil }
}

/// Active screen in the TV navigation stack.
enum TVScreen: Hashable {
    case tab(TVTab)
    case movie(Int64)
    case series(Int64)
}

/// Actions triggered by focusing or activating a `TVItem`.
enum TVAction: Hashable {
    case openMovie(Int64)
    case openSeries(Int64)
    case play(MediaItemRef, start: Double?)
    case playEpisode(Int64, start: Double?)
    case season(seriesID: Int64, number: Int)
    case watched(MediaItemRef, Bool)
    case watchlist(MediaItemRef, Bool)
    case favorite(MediaItemRef, Bool)
    case trailer(URL)
    case key(String)
    case backspace, clearQuery, voice
    case setting(String)
    case scope(LibraryScope)
    case toggleSort
    case toggleSortDirection
    case toggleBrowseStyle
    case exitTV
    case none
}

/// Layout style for a `TVRow`.
enum TVRowStyle {
    case landscape, poster, grid, coverflow, buttons, pills, keys, setting
}

/// Focusable item in TV mode.
struct TVItem: Identifiable, Hashable {
    var id: String
    var title: String
    var subtitle: String? = nil
    var image: ArtworkSource? = nil
    /// Full-screen background while focused.
    var backdrop: ArtworkSource? = nil
    var wash: ArtworkSource? = nil
    var logo: URL? = nil
    var overview: String? = nil
    var meta: String? = nil
    var badges: [String] = []
    var progress: Double? = nil
    var watched = false
    var unwatchedCount: Int? = nil
    var isOffline = false
    var blur = false
    var symbol: String? = nil      // buttons / pills
    var selected = false           // pills / toggles
    var dimmed = false
    var action: TVAction = .none
}

/// A horizontal shelf, 2D grid, pill bar, button strip, keyboard row, or setting row.
struct TVRow: Identifiable {
    var id: String
    var title: String?
    var style: TVRowStyle
    var items: [TVItem]
}

/// Header shown on detail screens (and dynamically updated when an episode is focused).
struct TVHeader: Equatable {
    var title: String
    var logo: URL?
    var backdrop: ArtworkSource?
    var wash: ArtworkSource? = nil
    var heading: String?
    var meta: String?
    var badges: [String] = []
    var overview: String?
    var ratings: [HeroRating] = []
}

// MARK: - 2D Focus Engine

extension TVMode {
    /// Moves focus in 2D across the tab bar, shelves, and `.grid` rows.
    func moveFocus(dRow: Int = 0, dCol: Int = 0) {
        if focusRow == -1 {
            // Tab bar.
            if dRow > 0, !rows.isEmpty {
                desktopButtonFocused = false
                focusRow = 0
                focusCol = rows[0].items.isEmpty ? 0 : min(memory(0), rows[0].items.count - 1)
            } else if desktopButtonFocused {
                if dCol < 0 { desktopButtonFocused = false }
            } else if dCol != 0, let i = TVTab.allCases.firstIndex(of: tab) {
                let n = i + dCol
                if n >= TVTab.allCases.count {
                    desktopButtonFocused = true
                } else if n >= 0 {
                    select(tab: TVTab.allCases[n])
                }
            }
            return
        }

        desktopButtonFocused = false
        guard rows.indices.contains(focusRow) else { return }
        let currentRow = rows[focusRow]

        if currentRow.style == .grid {
            moveInGrid(row: currentRow, dRow: dRow, dCol: dCol)
        } else if currentRow.style == .coverflow {
            if dRow != 0 {
                moveBetweenRows(target: focusRow + dRow)
            } else if dCol != 0 {
                coverFlow.press(dCol)
            }
        } else if dRow != 0 {
            moveBetweenRows(target: focusRow + dRow)
        } else if dCol != 0, !currentRow.items.isEmpty {
            focusCol = min(max(0, focusCol + dCol), currentRow.items.count - 1)
        }

        // Season pills switch as soon as they are focused (tvOS behaviour).
        if let item = focusedItem, case .season = item.action,
           rows.indices.contains(focusRow), rows[focusRow].style == .pills, !item.selected {
            perform(item.action)
        }
    }

    private func moveInGrid(row: TVRow, dRow: Int, dCol: Int) {
        let count = row.items.count
        let cols = max(1, gridColumns)

        if dCol != 0 {
            guard count > 0 else { return }
            focusCol = min(max(0, focusCol + dCol), count - 1)
            return
        }

        if dRow > 0 {
            guard count > 0 else {
                moveBetweenRows(target: focusRow + 1)
                return
            }
            let currentGridRow = focusCol / cols
            let lastGridRow = (count - 1) / cols
            if currentGridRow < lastGridRow {
                focusCol = min(focusCol + cols, count - 1)
            } else {
                moveBetweenRows(target: focusRow + 1)
            }
        } else if dRow < 0 {
            guard count > 0 else {
                moveBetweenRows(target: focusRow - 1)
                return
            }
            let currentGridRow = focusCol / cols
            if currentGridRow > 0 {
                focusCol = max(0, focusCol - cols)
            } else {
                moveBetweenRows(target: focusRow - 1)
            }
        }
    }

    private func moveBetweenRows(target: Int) {
        if target < 0 {
            if isTabScreen {
                remember()
                focusRow = -1
            }
            return
        }
        guard rows.indices.contains(target) else { return }
        remember()
        focusRow = target
        focusCol = rows[target].items.isEmpty ? 0 : min(memory(target), rows[target].items.count - 1)
        if rows[target].style == .coverflow { coverFlow.jump(to: focusCol) }
    }
}
