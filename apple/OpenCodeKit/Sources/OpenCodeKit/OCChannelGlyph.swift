import SwiftUI

/// A channel's icon in its own color on a clear pastel tile.
struct ChannelBadge: View {
    let icon: String
    let color: String
    var size: CGFloat = 30

    @Environment(\.duetPalette) private var palette
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Image(systemName: icon)
            .font(.system(size: size * 0.5, weight: .medium))
            .foregroundStyle(palette.channelTint(color))
            .frame(width: size, height: size)
            .background(palette.channelFill(color, dark: scheme == .dark),
                        in: RoundedRectangle(cornerRadius: size * 0.29, style: .continuous))
    }
}

/// A fixed symbol column keeps wide glyphs such as groups of people
/// aligned with narrow ones. The selection belongs to the whole row.
struct ChannelListGlyph: View {
    let icon: String
    let color: String
    var size: CGFloat = 20

    @Environment(\.duetPalette) private var palette
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            // A pastel fill behind the line gives each channel its own color
            // while the outline keeps the symbol legible at sidebar size.
            glyph.symbolVariant(.fill).foregroundStyle(palette.channelFill(color, dark: scheme == .dark))
            glyph.foregroundStyle(palette.channelTint(color))
        }
        .frame(width: size, height: size)
        .frame(width: size + 4, height: size + 4)
        .accessibilityHidden(true)
    }

    private var glyph: some View {
        Image(systemName: icon).resizable().scaledToFit().symbolRenderingMode(.monochrome)
    }
}

/// Shared symbols and spoken names for creating and customizing channels.
public enum DuetChannelIconCatalog {
    private static let entries: [(symbol: String, name: String)] = [
        ("number", "Channel"), ("infinity", "Infinity"), ("waveform", "Sound"), ("lightbulb", "Idea"),
        ("mic", "Microphone"), ("books.vertical", "Library"), ("note.text", "Notes"), ("gamecontroller", "Games"),
        ("headphones", "Audio"), ("checkmark.square", "Checklist"), ("calendar", "Calendar"), ("envelope", "Mail"), ("dollarsign.circle", "Money"),
        ("chart.bar", "Bar chart"), ("globe", "Globe"), ("mappin.and.ellipse", "Location"), ("house", "Home"),
        ("cube", "Box"), ("play.rectangle", "Play"), ("folder", "Folder"), ("pencil", "Pencil"),
        ("magnifyingglass", "Search"), ("heart", "Heart"), ("person.2", "People"), ("briefcase", "Briefcase"),
        ("book", "Book"), ("airplane", "Airplane"), ("car", "Car"), ("fork.knife", "Dining"),
        ("bag", "Bag"), ("gift", "Gift"), ("leaf", "Leaf"), ("music.note", "Music"),
        ("paintpalette", "Paint palette"), ("bolt", "Lightning"), ("megaphone", "Megaphone"), ("stethoscope", "Stethoscope"),
        ("scalemass", "Scale"), ("video", "Video"), ("chevron.left.forwardslash.chevron.right", "Code"), ("sparkles", "Sparkles"),
        ("star", "Star"), ("flag", "Flag"), ("bell", "Bell"), ("tag", "Tag"), ("bookmark", "Bookmark"), ("paperclip", "Paperclip"),
        ("doc.text", "Document"), ("tray", "Inbox"), ("archivebox", "Archive"), ("list.bullet", "List"), ("target", "Target"),
        ("chart.pie", "Pie chart"), ("chart.line.uptrend.xyaxis", "Growth chart"), ("creditcard", "Credit card"), ("cart", "Shopping cart"),
        ("building.2", "Buildings"), ("building.columns", "Bank"), ("graduationcap", "School"), ("newspaper", "News"),
        ("camera", "Camera"), ("photo", "Photo"), ("film", "Film"), ("tv", "Television"), ("theatermasks", "Theater"),
        ("guitars", "Guitars"), ("pianokeys", "Piano"), ("paintbrush", "Paintbrush"), ("scissors", "Scissors"), ("ruler", "Ruler"),
        ("hammer", "Hammer"), ("wrench.and.screwdriver", "Tools"), ("gearshape", "Gear"), ("terminal", "Terminal"),
        ("ladybug", "Bug"), ("cpu", "Processor"), ("server.rack", "Server"), ("desktopcomputer", "Computer"),
        ("iphone", "Phone"), ("applewatch", "Watch"), ("network", "Network"), ("wifi", "Wi-Fi"), ("cloud", "Cloud"),
        ("lock", "Lock"), ("key", "Key"), ("shield", "Shield"), ("eye", "Eye"), ("brain", "Brain"), ("cross.case", "First aid"),
        ("pills", "Medicine"), ("bed.double", "Bed"), ("figure.run", "Running"), ("dumbbell", "Exercise"), ("bicycle", "Bicycle"),
        ("tram", "Train"), ("map", "Map"), ("tent", "Camping"), ("mountain.2", "Mountains"), ("tree", "Tree"), ("pawprint", "Pets"),
        ("bird", "Bird"), ("fish", "Fish"), ("sun.max", "Sun"), ("moon", "Moon"), ("snowflake", "Snowflake"), ("flame", "Fire"),
        ("drop", "Water"), ("cup.and.saucer", "Coffee"), ("birthday.cake", "Birthday cake"), ("party.popper", "Party"),
        ("puzzlepiece", "Puzzle"), ("trophy", "Trophy"), ("crown", "Crown"), ("bubble.left.and.bubble.right", "Chat"),
        ("phone", "Call"), ("clock", "Clock"), ("hourglass", "Hourglass"), ("scroll", "Scroll"), ("wand.and.stars", "Magic wand"),
    ]

    public static let symbols = entries.map(\.symbol)

    /// The symbols whose name has every word of the search.
    static func symbols(matching query: String) -> [String] {
        let words = query.split(whereSeparator: \.isWhitespace)
        return entries.filter { entry in
            words.allSatisfy { entry.name.localizedStandardContains($0) || entry.symbol.localizedStandardContains($0) }
        }.map(\.symbol)
    }

    static func name(for symbol: String) -> String {
        if symbol == "shippingbox" { return "Package" }
        return entries.first { $0.symbol == symbol }?.name ?? symbol.replacingOccurrences(of: ".", with: " ").capitalized
    }

    public static let colors: [String] = [
        "gray", "red", "orange", "yellow", "green", "teal", "blue", "indigo", "purple", "pink",
    ]
}
