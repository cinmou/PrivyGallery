import AppIntents
import CoreGraphics
import ImageIO
import SwiftUI
import UIKit
import WidgetKit

struct StealthAlbumWidgetIntent: WidgetConfigurationIntent {
    nonisolated static let title: LocalizedStringResource = "相册小组件"
    nonisolated static let description = IntentDescription("选择要展示的相册。")

    @Parameter(title: "相册")
    var album: WidgetFacadeAlbumEntity?

    @Parameter(title: "相框", default: WidgetFrameOption.followAlbum)
    var frameStyle: WidgetFrameOption

    nonisolated init() {}
}

struct StealthAlbumWidgetEntry: TimelineEntry {
    enum Content {
        case textCard(title: String, subtitle: String)
        case photo(image: UIImage, borderStyle: WidgetBorderStyle)
    }

    let date: Date
    let destinationURL: URL
    let content: Content

    static var placeholder: StealthAlbumWidgetEntry {
        #if targetEnvironment(macCatalyst)
        StealthAlbumWidgetEntry(
            date: .now,
            destinationURL: QuickEntrySharedHandoff.makeBlankWidgetURL(),
            content: .textCard(
                title: String(localized: "快速打开"),
                subtitle: String(localized: "右键编辑选择相册")
            )
        )
        #else
        StealthAlbumWidgetEntry(
            date: .now,
            destinationURL: QuickEntrySharedHandoff.makeDisguiseCameraWidgetURL(),
            content: .textCard(
                title: String(localized: "快速打开相机"),
                subtitle: String(localized: "长按添加相册")
            )
        )
        #endif
    }
}

struct StealthAlbumTimelineProvider: AppIntentTimelineProvider {
    private static let renderScale: CGFloat = 2.0
    private static let maxPixelEdge: CGFloat = 1100

    func placeholder(in context: Context) -> StealthAlbumWidgetEntry {
        .placeholder
    }

    func snapshot(for configuration: StealthAlbumWidgetIntent, in context: Context) async -> StealthAlbumWidgetEntry {
        makeSingleEntry(
            for: configuration,
            family: context.family,
            displaySize: context.displaySize,
            now: .now
        )
    }

    func timeline(for configuration: StealthAlbumWidgetIntent, in context: Context) async -> Timeline<StealthAlbumWidgetEntry> {
        let now = Date.now
        let isPro = WidgetFacadeStore.isProUnlocked()

        guard isPro else {
            return Timeline(entries: [makeNonProEntry(date: now)], policy: .never)
        }

        guard let selectedAlbum = configuration.album,
              !selectedAlbum.isQuickLaunch,
              let albumID = selectedAlbum.albumUUID,
              let album = WidgetFacadeStore.publicAlbum(id: albumID),
              !album.photos.isEmpty else {
            return Timeline(entries: [makeProEmptyEntry(date: now)], policy: .never)
        }

        let borderStyle = configuration.frameStyle.resolved(fallback: album.borderStyle)
        let destinationURL = QuickEntrySharedHandoff.makeFacadeAlbumURL(albumID: album.id)
        let photoPointSize = Self.photoPointSize(
            for: context.family,
            displaySize: context.displaySize,
            borderStyle: borderStyle
        )

        guard let intervalSeconds = album.rotationInterval.seconds,
              album.photos.count > 1 else {
            if let image = firstDecodableImage(in: album, photoPointSize: photoPointSize) {
                let entry = StealthAlbumWidgetEntry(
                    date: now,
                    destinationURL: destinationURL,
                    content: .photo(
                        image: image,
                        borderStyle: borderStyle
                    )
                )
                return Timeline(entries: [entry], policy: .never)
            }
            return Timeline(entries: [makeProEmptyEntry(date: now)], policy: .never)
        }

        let decodedImages: [UIImage] = album.photos.compactMap { photo in
            Self.loadDisplayImage(
                albumID: album.id,
                filename: photo.displayFilename,
                photoPointSize: photoPointSize
            )
        }

        guard !decodedImages.isEmpty else {
            return Timeline(entries: [makeProEmptyEntry(date: now)], policy: .never)
        }

        if decodedImages.count == 1 {
            let entry = StealthAlbumWidgetEntry(
                date: now,
                destinationURL: destinationURL,
                content: .photo(
                    image: decodedImages[0],
                    borderStyle: borderStyle
                )
            )
            return Timeline(entries: [entry], policy: .never)
        }

        let entryCount = min(max(decodedImages.count * 2, 8), 16)
        let entries: [StealthAlbumWidgetEntry] = (0..<entryCount).map { step in
            StealthAlbumWidgetEntry(
                date: now.addingTimeInterval(Double(step) * intervalSeconds),
                destinationURL: destinationURL,
                content: .photo(
                    image: decodedImages[step % decodedImages.count],
                    borderStyle: borderStyle
                )
            )
        }

        return Timeline(entries: entries, policy: .atEnd)
    }

    private func makeSingleEntry(
        for configuration: StealthAlbumWidgetIntent,
        family: WidgetFamily,
        displaySize: CGSize,
        now: Date
    ) -> StealthAlbumWidgetEntry {
        let isPro = WidgetFacadeStore.isProUnlocked()

        guard isPro else {
            return makeNonProEntry(date: now)
        }

        guard let selectedAlbum = configuration.album,
              !selectedAlbum.isQuickLaunch,
              let albumID = selectedAlbum.albumUUID,
              let album = WidgetFacadeStore.publicAlbum(id: albumID),
              !album.photos.isEmpty else {
            return makeProEmptyEntry(date: now)
        }

        let borderStyle = configuration.frameStyle.resolved(fallback: album.borderStyle)
        let photoPointSize = Self.photoPointSize(
            for: family,
            displaySize: displaySize,
            borderStyle: borderStyle
        )
        guard let image = firstDecodableImage(in: album, photoPointSize: photoPointSize) else {
            return makeProEmptyEntry(date: now)
        }

        return StealthAlbumWidgetEntry(
            date: now,
            destinationURL: QuickEntrySharedHandoff.makeFacadeAlbumURL(albumID: album.id),
            content: .photo(
                image: image,
                borderStyle: borderStyle
            )
        )
    }

    private func makeProEmptyEntry(date: Date) -> StealthAlbumWidgetEntry {
        #if targetEnvironment(macCatalyst)
        StealthAlbumWidgetEntry(
            date: date,
            destinationURL: QuickEntrySharedHandoff.makeBlankWidgetURL(),
            content: .textCard(
                title: String(localized: "快速打开"),
                subtitle: String(localized: "右键编辑选择相册")
            )
        )
        #else
        StealthAlbumWidgetEntry(
            date: date,
            destinationURL: QuickEntrySharedHandoff.makeDisguiseCameraWidgetURL(),
            content: .textCard(
                title: String(localized: "快速打开相机"),
                subtitle: String(localized: "长按添加相册")
            )
        )
        #endif
    }

    private func makeNonProEntry(date: Date) -> StealthAlbumWidgetEntry {
        StealthAlbumWidgetEntry(
            date: date,
            destinationURL: QuickEntrySharedHandoff.makeBlankWidgetURL(),
            content: .textCard(
                title: String(localized: "点击打开私影相册"),
                subtitle: String(localized: "购买会员获得完整的小组件功能")
            )
        )
    }

    private func firstDecodableImage(
        in album: WidgetFacadePublicAlbum,
        photoPointSize: CGSize
    ) -> UIImage? {
        for photo in album.photos {
            if let image = Self.loadDisplayImage(
                albumID: album.id,
                filename: photo.displayFilename,
                photoPointSize: photoPointSize
            ) {
                return image
            }
        }
        return nil
    }

    static func photoPointSize(
        for family: WidgetFamily,
        displaySize: CGSize,
        borderStyle: WidgetBorderStyle
    ) -> CGSize {
        let widgetSize: CGSize
        if displaySize.width.isFinite,
           displaySize.height.isFinite,
           displaySize.width > 10,
           displaySize.height > 10 {
            widgetSize = displaySize
        } else {
            switch family {
            case .systemSmall:
                widgetSize = CGSize(width: 158, height: 158)
            case .systemMedium:
                widgetSize = CGSize(width: 338, height: 158)
            case .systemLarge:
                widgetSize = CGSize(width: 338, height: 354)
            case .systemExtraLarge:
                widgetSize = CGSize(width: 700, height: 354)
            default:
                widgetSize = CGSize(width: 158, height: 158)
            }
        }

        switch borderStyle {
        case .none:
            return widgetSize
        case .thinWhite, .thinDark:
            return CGSize(
                width: max(40, widgetSize.width - 20),
                height: max(40, widgetSize.height - 20)
            )
        case .woodFrame:
            return CGSize(
                width: max(40, widgetSize.width - 22),
                height: max(40, widgetSize.height - 22)
            )
        }
    }

    static func effectiveScale(for photoPointSize: CGSize) -> CGFloat {
        let maxPointEdge = max(photoPointSize.width, photoPointSize.height)
        guard maxPointEdge > 0 else { return renderScale }
        if maxPointEdge * renderScale > maxPixelEdge {
            return maxPixelEdge / maxPointEdge
        }
        return renderScale
    }

    private static func loadDisplayImage(
        albumID: UUID,
        filename: String,
        photoPointSize: CGSize
    ) -> UIImage? {
        guard let url = WidgetFacadeStore.photoDisplayFileURL(albumID: albumID, filename: filename) else {
            return nil
        }
        return renderDisplayImage(from: url, photoPointSize: photoPointSize)
    }

    static func renderDisplayImage(from url: URL, photoPointSize: CGSize) -> UIImage? {
        guard photoPointSize.width > 0, photoPointSize.height > 0 else {
            return nil
        }

        let scale = effectiveScale(for: photoPointSize)
        let maxPointEdge = max(photoPointSize.width, photoPointSize.height)
        let decodeMaxPixelSize = max(400, Int(ceil(maxPointEdge * scale * 1.2)))

        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
            return nil
        }
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: decodeMaxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, thumbnailOptions as CFDictionary) else {
            return nil
        }

        let pixelWidth = max(1, Int(round(photoPointSize.width * scale)))
        let pixelHeight = max(1, Int(round(photoPointSize.height * scale)))
        let targetWidth = CGFloat(pixelWidth)
        let targetHeight = CGFloat(pixelHeight)
        let sourceWidth = CGFloat(cgImage.width)
        let sourceHeight = CGFloat(cgImage.height)
        guard sourceWidth > 0, sourceHeight > 0 else {
            return nil
        }

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? cgImage.colorSpace else {
            return nil
        }
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        guard let context = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        let fillScale = max(targetWidth / sourceWidth, targetHeight / sourceHeight)
        let drawWidth = sourceWidth * fillScale
        let drawHeight = sourceHeight * fillScale
        let drawRect = CGRect(
            x: (targetWidth - drawWidth) * 0.5,
            y: (targetHeight - drawHeight) * 0.5,
            width: drawWidth,
            height: drawHeight
        )

        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        context.interpolationQuality = .high
        context.draw(cgImage, in: drawRect)

        guard let outputCGImage = context.makeImage() else {
            return nil
        }
        return UIImage(cgImage: outputCGImage, scale: scale, orientation: .up)
    }
}

struct StealthAlbumWidget: Widget {
    let kind = "com.cinmouice.MediaVault.StealthAlbumWidget"

    private var families: [WidgetFamily] {
        [.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge]
    }

    var body: some WidgetConfiguration {
        AppIntentConfiguration(
            kind: kind,
            intent: StealthAlbumWidgetIntent.self,
            provider: StealthAlbumTimelineProvider()
        ) { entry in
            StealthAlbumWidgetEntryView(entry: entry)
        }
        .configurationDisplayName(String(localized: "相册"))
        .description(String(localized: "展示相册照片。"))
        .supportedFamilies(families)
        .contentMarginsDisabled()
    }
}

private struct StealthAlbumWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var colorScheme
    let entry: StealthAlbumWidgetEntry

    var body: some View {
        homeScreenContent
            .widgetURL(entry.destinationURL)
    }

    @ViewBuilder
    private var homeScreenContent: some View {
        switch entry.content {
        case let .textCard(title, subtitle):
            textCardView(title: title, subtitle: subtitle)
                .containerBackground(for: .widget) {
                    blankCardBackground
                }
        case let .photo(image, borderStyle):
            photoView(image: image, borderStyle: borderStyle)
        }
    }

    private func textCardView(title: String, subtitle: String) -> some View {
        let isDark = colorScheme == .dark
        let primaryText = isDark ? Color.white : Color(red: 0.11, green: 0.12, blue: 0.14)
        let secondaryText = isDark ? Color.white.opacity(0.62) : Color(red: 0.42, green: 0.44, blue: 0.49)
        let titleFont: Font = switch family {
        case .systemSmall:
            .subheadline.weight(.semibold)
        case .systemMedium:
            .headline.weight(.semibold)
        default:
            .title3.weight(.semibold)
        }
        let subtitleFont: Font = switch family {
        case .systemSmall:
            .caption
        default:
            .subheadline
        }

        return VStack(spacing: family == .systemSmall ? 6 : 8) {
            Text(title)
                .font(titleFont)
                .foregroundStyle(primaryText)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.75)

            Text(subtitle)
                .font(subtitleFont)
                .foregroundStyle(secondaryText)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .minimumScaleFactor(0.75)
        }
        .padding(family == .systemSmall ? 12 : 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private var blankCardBackground: some View {
        let isDark = colorScheme == .dark
        return ZStack {
            LinearGradient(
                colors: isDark
                    ? [Color(red: 0.14, green: 0.15, blue: 0.17), Color(red: 0.09, green: 0.10, blue: 0.12)]
                    : [Color(red: 0.98, green: 0.98, blue: 0.99), Color(red: 0.92, green: 0.93, blue: 0.95)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            RadialGradient(
                colors: [
                    isDark ? Color.white.opacity(0.06) : Color.white.opacity(0.75),
                    Color.clear
                ],
                center: .topTrailing,
                startRadius: 4,
                endRadius: 180
            )
        }
    }

    @ViewBuilder
    private func photoView(
        image: UIImage,
        borderStyle: WidgetBorderStyle
    ) -> some View {
        switch borderStyle {
        case .none:
            Image(uiImage: image)
                .resizable()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .containerBackground(.black, for: .widget)

        case .thinWhite:
            concentricFramedPhoto(
                image: image,
                strokeColor: Color.black.opacity(0.08)
            )
            .containerBackground(Color(red: 0.965, green: 0.957, blue: 0.937), for: .widget)

        case .thinDark:
            concentricFramedPhoto(
                image: image,
                strokeColor: Color.white.opacity(0.18)
            )
            .containerBackground(for: .widget) {
                LinearGradient(
                    colors: [
                        Color(red: 0.13, green: 0.13, blue: 0.15),
                        Color(red: 0.08, green: 0.08, blue: 0.09)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }

        case .woodFrame:
            woodFramedPhoto(image: image)
                .containerBackground(for: .widget) {
                    woodFrameBackground
                }
        }
    }

    private func concentricFramedPhoto(
        image: UIImage,
        strokeColor: Color
    ) -> some View {
        Image(uiImage: image)
            .resizable()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(ContainerRelativeShape())
            .overlay(
                ContainerRelativeShape()
                    .strokeBorder(strokeColor, lineWidth: 0.75)
            )
            .padding(10)
    }

    private func woodFramedPhoto(image: UIImage) -> some View {
        Image(uiImage: image)
            .resizable()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(ContainerRelativeShape())
            .overlay(
                ContainerRelativeShape()
                    .strokeBorder(Color.black.opacity(0.08), lineWidth: 0.5)
            )
            .padding(2)
            .background(
                ContainerRelativeShape()
                    .fill(Color(red: 0.97, green: 0.96, blue: 0.93))
            )
            .overlay(
                ContainerRelativeShape()
                    .strokeBorder(Color.black.opacity(0.22), lineWidth: 0.75)
            )
            .padding(9)
    }

    private var woodFrameBackground: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.800, green: 0.627, blue: 0.447),
                    Color(red: 0.710, green: 0.525, blue: 0.345),
                    Color(red: 0.620, green: 0.435, blue: 0.267)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            LinearGradient(
                stops: [
                    .init(color: Color(red: 0.40, green: 0.24, blue: 0.11).opacity(0.06), location: 0.00),
                    .init(color: .clear, location: 0.08),
                    .init(color: Color(red: 0.96, green: 0.84, blue: 0.68).opacity(0.08), location: 0.17),
                    .init(color: .clear, location: 0.26),
                    .init(color: Color(red: 0.36, green: 0.21, blue: 0.09).opacity(0.07), location: 0.38),
                    .init(color: .clear, location: 0.48),
                    .init(color: Color(red: 0.95, green: 0.82, blue: 0.66).opacity(0.07), location: 0.59),
                    .init(color: .clear, location: 0.71),
                    .init(color: Color(red: 0.38, green: 0.22, blue: 0.10).opacity(0.08), location: 0.83),
                    .init(color: .clear, location: 0.92),
                    .init(color: Color(red: 0.95, green: 0.83, blue: 0.67).opacity(0.06), location: 1.00)
                ],
                startPoint: UnitPoint(x: 0.0, y: 0.15),
                endPoint: UnitPoint(x: 1.0, y: 0.85)
            )

            LinearGradient(
                colors: [
                    Color.white.opacity(0.10),
                    Color.clear,
                    Color.black.opacity(0.12)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            ContainerRelativeShape()
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.black.opacity(0.18),
                            Color.black.opacity(0.06),
                            Color.white.opacity(0.10)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 2
                )
                .padding(7.5)
        }
    }
}
