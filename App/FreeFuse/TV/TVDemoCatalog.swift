import Foundation

/// Public poster metadata for the TV-mode recording view. Entries have no library or playback ID.
enum TVDemoCatalog {
    static let creditURL = URL(string: "https://www.tvmaze.com/")!
    private static let posterBase = URL(string: "https://static.tvmaze.com/uploads/images/original_untouched/")!

    private struct Show {
        let id: Int
        let title: String
        let originalTitle: String
        let year: Int
        let posterPath: String

        init(_ id: Int, _ title: String, _ originalTitle: String, _ year: Int, _ posterPath: String) {
            self.id = id
            self.title = title
            self.originalTitle = originalTitle
            self.year = year
            self.posterPath = posterPath
        }

        var item: TVItem {
            let poster: ArtworkSource = .remote(posterBase.appendingPathComponent(posterPath))
            return TVItem(id: "demo-show-\(id)", title: title, originalTitle: originalTitle,
                          image: poster, wash: poster,
                          meta: "\(year)")
        }
    }

    private static let shows = [
        Show(527, "黑道家族", "The Sopranos", 1999, "4/11341.jpg"),
        Show(179, "火线", "The Wire", 2002, "504/1260189.jpg"),
        Show(82, "权力的游戏", "Game of Thrones", 2011, "498/1245274.jpg"),
        Show(465, "兄弟连", "Band of Brothers", 2001, "80/201679.jpg"),
        Show(30770, "切尔诺贝利", "Chernobyl", 2019, "193/482599.jpg"),
        Show(618, "风骚律师", "Better Call Saul", 2015, "501/1253515.jpg"),
        Show(169, "绝命毒师", "Breaking Bad", 2008, "501/1253519.jpg"),
        Show(5, "真探", "True Detective", 2014, "490/1226764.jpg"),
        Show(32, "冰血暴", "Fargo", 2014, "487/1219631.jpg"),
        Show(23470, "继承之战", "Succession", 2018, "453/1134275.jpg"),
        Show(44933, "人生切割术", "Severance", 2022, "548/1371406.jpg"),
        Show(385, "广告狂人", "Mad Men", 2007, "2/5589.jpg"),
        Show(118, "豪斯医生", "House", 2004, "357/894990.jpg"),
        Show(523, "白宫风云", "The West Wing", 1999, "4/11284.jpg"),
        Show(1871, "黑客军团", "Mr. Robot", 2015, "211/528026.jpg"),
        Show(526, "办公室（美版）", "The Office", 2005, "481/1204342.jpg"),
        Show(367, "六尺之下", "Six Feet Under", 2001, "2/5480.jpg"),
        Show(2993, "怪奇物语", "Stranger Things", 2016, "595/1489169.jpg"),
    ]

    @MainActor
    static func build() -> TVContent.Built {
        let items = shows.map(\.item)
        let centered = shows.firstIndex { $0.id == 169 } ?? 0
        ArtworkLoader.shared.prefetch(items.compactMap(\.image), maxPixel: TVCoverFlowController.artworkMaxPixel, maxDiskWarm: items.count)
        return TVContent.Built(rows: [TVRow(id: "demo-shows", title: nil, style: .coverflow, items: items)],
                               initialCol: centered)
    }
}
