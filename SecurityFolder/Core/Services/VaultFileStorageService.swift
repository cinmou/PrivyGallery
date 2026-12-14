import AVFoundation
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

struct StoredMediaFile: Sendable {
    let relativePath: String
    let mediaKind: MediaKind
    let displayName: String
    let originalFilename: String
    let contentTypeIdentifier: String
    let byteCount: Int64
    let originalCapturedAt: Date?
    let locationLatitude: Double?
    let locationLongitude: Double?
    var videoDuration: Double? = nil
}

enum VaultFileStorageError: LocalizedError {
    case unsupportedType
    case unreadableData
    case advancedDataProtectionEnabled

    var errorDescription: String? {
        switch self {
        case .unsupportedType:
            return String(localized: "不支持的文件类型。")
        case .unreadableData:
            return String(localized: "无法读取导入的文件数据。")
        case .advancedDataProtectionEnabled:
            return String(localized: "安全预览模式已开启，受保护媒体不提供临时解密文件。")
        }
    }
}

final class VaultFileStorageService {
    nonisolated static let shared = VaultFileStorageService()

    nonisolated(unsafe) private let fileManager = FileManager.default
    private let cryptoService = VaultCryptoService.shared

    private init() {}

    nonisolated func fileURL(for storedPath: String) -> URL {
        let normalizedPath = normalizedRelativePath(for: storedPath)
        guard !normalizedPath.isEmpty,
              !normalizedPath.hasPrefix("/"),
              !normalizedPath.contains("\0") else {
            return invalidPathSentinelURL
        }

        let components = normalizedPath.split(separator: "/").map(String.init)
        guard !components.isEmpty,
              !components.contains("."),
              !components.contains("..") else {
            return invalidPathSentinelURL
        }

        let candidateURL = components.reduce(documentsDirectory) { partialURL, pathComponent in
            partialURL.appendingPathComponent(pathComponent, isDirectory: false)
        }.standardizedFileURL

        let vaultRootPath = vaultStorageRootDirectory.standardizedFileURL.path(percentEncoded: false)
        let requiredPrefix = vaultRootPath.hasSuffix("/") ? vaultRootPath : vaultRootPath + "/"
        guard candidateURL.path(percentEncoded: false).hasPrefix(requiredPrefix) else {
            return invalidPathSentinelURL
        }

        return candidateURL
    }

    nonisolated func fileExists(at storedPath: String) -> Bool {
        fileManager.fileExists(atPath: fileURL(for: storedPath).path(percentEncoded: false))
    }

    nonisolated func byteCount(for storedPath: String) -> Int64 {
        let url = fileURL(for: storedPath)
        return byteCount(at: url)
    }

    nonisolated func normalizedRelativePath(for storedPath: String) -> String {
        if let vaultStoragePath = suffixPath(after: "VaultStorage", in: storedPath) {
            return "VaultStorage/" + vaultStoragePath
        }

        if storedPath.hasPrefix("/") {
            if let documentsPath = suffixPath(after: "Documents", in: storedPath) {
                return existingRelativePath(matchingFilenameIn: documentsPath) ?? documentsPath
            }
            return storedPath
        }

        return existingRelativePath(matchingFilenameIn: storedPath) ?? storedPath
    }

    nonisolated private func byteCount(at url: URL) -> Int64 {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path(percentEncoded: false)),
              let size = attributes[.size] as? NSNumber else {
            return 0
        }
        return size.int64Value
    }

    func importFile(
        from sourceURL: URL,
        space: VaultSpaceKind
    ) async throws -> StoredMediaFile {
        let didAccess = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        let mediaKind = try mediaKind(for: sourceURL)
        let fileExtension = sourceURL.pathExtension
        let destinationDirectory = try activeDirectory(for: space)
        let storedFilename = "\(UUID().uuidString).\(fileExtension)"
        let destinationURL = destinationDirectory.appendingPathComponent(storedFilename)
        let relativePath = relativePath(for: destinationURL)
        let metadata = await ImportedMediaMetadataExtractor.metadata(forFileAt: sourceURL, mediaKind: mediaKind)

        try cryptoService.encryptImportedFile(from: sourceURL, to: destinationURL, space: space)
        let byteCount = self.byteCount(at: destinationURL)

        return StoredMediaFile(
            relativePath: relativePath,
            mediaKind: mediaKind,
            displayName: sourceURL.deletingPathExtension().lastPathComponent,
            originalFilename: sourceURL.lastPathComponent,
            contentTypeIdentifier: UTType(filenameExtension: fileExtension)?.identifier ?? "",
            byteCount: byteCount,
            originalCapturedAt: metadata.originalCapturedAt,
            locationLatitude: metadata.locationLatitude,
            locationLongitude: metadata.locationLongitude,
            videoDuration: metadata.videoDuration
        )
    }

    /// 将相机拍摄的静态照片直接从内存加密写入保险箱，不落明文临时文件、不记录定位信息。
    nonisolated func importCapturedPhotoData(
        _ data: Data,
        fileExtension: String,
        displayName: String,
        capturedAt: Date,
        space: VaultSpaceKind
    ) throws -> StoredMediaFile {
        guard !data.isEmpty else {
            throw VaultFileStorageError.unreadableData
        }
        let normalizedExt = fileExtension.isEmpty ? "heic" : fileExtension.lowercased()
        let destinationDirectory = try activeDirectory(for: space)
        let storedFilename = "\(UUID().uuidString).\(normalizedExt)"
        let destinationURL = destinationDirectory.appendingPathComponent(storedFilename)
        let relativePath = relativePath(for: destinationURL)

        try cryptoService.encryptPlaintextData(data, to: destinationURL, space: space)
        let byteCount = self.byteCount(at: destinationURL)
        let originalFilename = "\(displayName).\(normalizedExt)"

        return StoredMediaFile(
            relativePath: relativePath,
            mediaKind: .photo,
            displayName: displayName,
            originalFilename: originalFilename,
            contentTypeIdentifier: UTType(filenameExtension: normalizedExt)?.identifier ?? UTType.heic.identifier,
            byteCount: byteCount,
            originalCapturedAt: capturedAt,
            locationLatitude: nil,
            locationLongitude: nil,
            videoDuration: nil
        )
    }

    /// 将相机录制的临时视频直接流式加密写入保险箱，记录拍摄时间与时长，不记录定位信息。
    nonisolated func importCapturedVideoFile(
        from sourceURL: URL,
        displayName: String,
        capturedAt: Date,
        space: VaultSpaceKind
    ) async throws -> StoredMediaFile {
        let fileExtension = sourceURL.pathExtension.isEmpty ? "mov" : sourceURL.pathExtension.lowercased()
        let destinationDirectory = try activeDirectory(for: space)
        let storedFilename = "\(UUID().uuidString).\(fileExtension)"
        let destinationURL = destinationDirectory.appendingPathComponent(storedFilename)
        let relativePath = relativePath(for: destinationURL)

        let asset = AVURLAsset(url: sourceURL)
        let rawDuration = try? await asset.load(.duration).seconds
        let videoDuration = rawDuration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }

        try cryptoService.encryptImportedFile(from: sourceURL, to: destinationURL, space: space)
        let byteCount = self.byteCount(at: destinationURL)
        let originalFilename = "\(displayName).\(fileExtension)"

        return StoredMediaFile(
            relativePath: relativePath,
            mediaKind: .video,
            displayName: displayName,
            originalFilename: originalFilename,
            contentTypeIdentifier: UTType(filenameExtension: fileExtension)?.identifier ?? UTType.quickTimeMovie.identifier,
            byteCount: byteCount,
            originalCapturedAt: capturedAt,
            locationLatitude: nil,
            locationLongitude: nil,
            videoDuration: videoDuration
        )
    }

    nonisolated func duplicateFile(at relativePath: String, space: VaultSpaceKind) throws -> StoredMediaFile {
        let sourceURL = fileURL(for: relativePath)
        let mediaKind = try mediaKind(for: sourceURL)
        let fileExtension = sourceURL.pathExtension
        let destinationDirectory = try activeDirectory(for: space)
        let destinationURL = destinationDirectory.appendingPathComponent("\(UUID().uuidString).\(fileExtension)")
        let destinationRelativePath = self.relativePath(for: destinationURL)

        try fileManager.copyItem(at: sourceURL, to: destinationURL)
        try fileManager.setAttributes(
            [.protectionKey: FileProtectionType.complete],
            ofItemAtPath: destinationURL.path(percentEncoded: false)
        )
        let byteCount = self.byteCount(at: destinationURL)

        return StoredMediaFile(
            relativePath: destinationRelativePath,
            mediaKind: mediaKind,
            displayName: sourceURL.deletingPathExtension().lastPathComponent,
            originalFilename: sourceURL.lastPathComponent,
            contentTypeIdentifier: UTType(filenameExtension: fileExtension)?.identifier ?? "",
            byteCount: byteCount,
            originalCapturedAt: nil,
            locationLatitude: nil,
            locationLongitude: nil
        )
    }

    func storeAlbumCoverImage(_ image: UIImage, albumID: UUID, space: VaultSpaceKind) throws -> String {
        let coversDirectory = try ensureDirectoryExists(
            documentsDirectory
                .appendingPathComponent("VaultStorage")
                .appendingPathComponent(directoryName(for: space))
                .appendingPathComponent("AlbumCovers")
        )

        let destinationURL = coversDirectory.appendingPathComponent("\(albumID.uuidString).jpg")
        guard let data = image.jpegData(compressionQuality: 0.88) else {
            throw VaultFileStorageError.unreadableData
        }

        try cryptoService.encryptPlaintextData(data, to: destinationURL, space: space)
        return relativePath(for: destinationURL)
    }

    nonisolated func albumCoverImage(for relativePath: String) -> UIImage? {
        let space: VaultSpaceKind = relativePath.split(separator: "/").contains("Space_B") ? .spaceB : .spaceA
        guard let data = try? cryptoService.decryptedData(forEncryptedFileAt: fileURL(for: relativePath), space: space) else {
            return nil
        }
        return UIImage(data: data)
    }

    func moveToTrash(relativePath: String, space: VaultSpaceKind) throws -> String {
        try move(relativePath: relativePath, to: trashDirectory(for: space))
    }

    func restoreFromTrash(relativePath: String, space: VaultSpaceKind) throws -> String {
        try move(relativePath: relativePath, to: activeDirectory(for: space))
    }

    nonisolated func removeFile(relativePath: String) throws {
        let url = fileURL(for: relativePath)
        guard fileManager.fileExists(atPath: url.path(percentEncoded: false)) else { return }
        try fileManager.removeItem(at: url)
    }

    nonisolated func removeSpaceStorageDirectory(for space: VaultSpaceKind) {
        let directoryURL = spaceDirectory(for: space)
        if fileManager.fileExists(atPath: directoryURL.path(percentEncoded: false)) {
            try? fileManager.removeItem(at: directoryURL)
        }
    }

    nonisolated func promoteSecondaryStorageDirectoryToPrimary() throws {
        let primaryURL = spaceDirectory(for: .spaceA)
        let secondaryURL = spaceDirectory(for: .spaceB)

        if fileManager.fileExists(atPath: primaryURL.path(percentEncoded: false)) {
            try fileManager.removeItem(at: primaryURL)
        }

        if fileManager.fileExists(atPath: secondaryURL.path(percentEncoded: false)) {
            try fileManager.moveItem(at: secondaryURL, to: primaryURL)
            excludeFromBackup(vaultStorageRootDirectory)
            excludeFromBackup(primaryURL)
        }
    }

    nonisolated func decryptedTemporaryURL(
        for relativePath: String,
        originalFilename: String,
        space: VaultSpaceKind,
        cacheResult: Bool = true,
        exportGeneration: Int? = nil
    ) throws -> URL {
        return try cryptoService.decryptedTemporaryURL(
            forEncryptedFileAt: fileURL(for: relativePath),
            relativePath: relativePath,
            originalFilename: originalFilename,
            space: space,
            cacheResult: cacheResult,
            exportGeneration: exportGeneration
        )
    }

    func clearDecryptedTemporaryFile(for relativePath: String) {
        cryptoService.clearTemporaryFile(relativePath: relativePath)
    }

    nonisolated func clearDecryptedTemporaryURLIfManaged(_ url: URL) {
        cryptoService.clearTemporaryURLIfManaged(url)
    }

    nonisolated func decryptedData(for relativePath: String, space: VaultSpaceKind) throws -> Data {
        try cryptoService.decryptedData(
            forEncryptedFileAt: fileURL(for: relativePath),
            space: space
        )
    }

    nonisolated func makeEncryptedStreamReader(for relativePath: String, space: VaultSpaceKind) throws -> VaultEncryptedStreamReader {
        try cryptoService.makeEncryptedStreamReader(
            forEncryptedFileAt: fileURL(for: relativePath),
            space: space
        )
    }

    @discardableResult
    func migrateFileToEncryptedStorageIfNeeded(relativePath: String, space: VaultSpaceKind) throws -> Bool {
        try cryptoService.migrateFileToEncryptedStorageIfNeeded(at: fileURL(for: relativePath), space: space)
    }

    private func move(relativePath: String, to directory: URL) throws -> String {
        let sourceURL = fileURL(for: relativePath)
        let destinationURL = directory.appending(path: sourceURL.lastPathComponent)

        if sourceURL == destinationURL, fileManager.fileExists(atPath: sourceURL.path(percentEncoded: false)) {
            return relativePath
        }

        if fileManager.fileExists(atPath: destinationURL.path(percentEncoded: false)) {
            try fileManager.removeItem(at: destinationURL)
        }

        try fileManager.moveItem(at: sourceURL, to: destinationURL)
        return self.relativePath(for: destinationURL)
    }

    nonisolated private func mediaKind(for sourceURL: URL) throws -> MediaKind {
        let fileType = UTType(filenameExtension: sourceURL.pathExtension)
        if fileType?.conforms(to: .movie) == true {
            return .video
        }
        if fileType?.conforms(to: .image) == true {
            return .photo
        }
        throw VaultFileStorageError.unsupportedType
    }

    /// Encrypt a Live Photo companion video file and store it alongside the still image.
    /// Returns the vault-relative path of the encrypted companion file.
    func importCompanionFile(from sourceURL: URL, space: VaultSpaceKind) throws -> String {
        let didAccess = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess { sourceURL.stopAccessingSecurityScopedResource() }
        }
        let fileExtension = sourceURL.pathExtension.isEmpty ? "mov" : sourceURL.pathExtension
        let destinationDirectory = try activeDirectory(for: space)
        let storedFilename = "\(UUID().uuidString).\(fileExtension)"
        let destinationURL = destinationDirectory.appendingPathComponent(storedFilename)
        try cryptoService.encryptImportedFile(from: sourceURL, to: destinationURL, space: space)
        return relativePath(for: destinationURL)
    }

    nonisolated private func relativePath(for url: URL) -> String {
        if let vaultStoragePath = suffixPath(after: "VaultStorage", in: url.path(percentEncoded: false)) {
            return "VaultStorage/" + vaultStoragePath
        }

        if let documentsPath = suffixPath(after: "Documents", in: url.path(percentEncoded: false)) {
            return documentsPath
        }

        return url.lastPathComponent
    }

    nonisolated private func suffixPath(after marker: String, in path: String) -> String? {
        let components = URL(fileURLWithPath: path).pathComponents
        guard let markerIndex = components.lastIndex(of: marker) else {
            return nil
        }

        let suffixComponents = components.dropFirst(markerIndex + 1)
        guard !suffixComponents.isEmpty else {
            return nil
        }

        return suffixComponents.joined(separator: "/")
    }

    nonisolated private func existingRelativePath(matchingFilenameIn storedPath: String) -> String? {
        let filename = URL(fileURLWithPath: storedPath).lastPathComponent
        guard !filename.isEmpty else {
            return nil
        }

        let vaultStorageURL = documentsDirectory.appendingPathComponent("VaultStorage")
        guard let enumerator = fileManager.enumerator(
            at: vaultStorageURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        for case let fileURL as URL in enumerator where fileURL.lastPathComponent == filename {
            return relativePath(for: fileURL)
        }

        return nil
    }

    nonisolated private func activeDirectory(for space: VaultSpaceKind) throws -> URL {
        try ensureDirectoryExists(
            documentsDirectory
                .appendingPathComponent("VaultStorage")
                .appendingPathComponent(directoryName(for: space))
                .appendingPathComponent("Active")
        )
    }

    private func trashDirectory(for space: VaultSpaceKind) throws -> URL {
        try ensureDirectoryExists(
            documentsDirectory
                .appendingPathComponent("VaultStorage")
                .appendingPathComponent(directoryName(for: space))
                .appendingPathComponent("Trash")
        )
    }

    nonisolated private func ensureDirectoryExists(_ url: URL) throws -> URL {
        if !fileManager.fileExists(atPath: url.path(percentEncoded: false)) {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let vaultRoot = vaultStorageRootDirectory.standardizedFileURL
        excludeFromBackup(vaultRoot)
        var current = url.standardizedFileURL
        let rootPath = vaultRoot.path(percentEncoded: false)
        while current.path(percentEncoded: false).hasPrefix(rootPath) {
            excludeFromBackup(current)
            if current == vaultRoot { break }
            let parent = current.deletingLastPathComponent().standardizedFileURL
            if parent == current { break }
            current = parent
        }
        return url
    }

    nonisolated private func excludeFromBackup(_ url: URL) {
        var resourceURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? resourceURL.setResourceValues(values)
    }

    nonisolated private var vaultStorageRootDirectory: URL {
        documentsDirectory.appendingPathComponent("VaultStorage", isDirectory: true)
    }

    nonisolated private var invalidPathSentinelURL: URL {
        vaultStorageRootDirectory
            .appendingPathComponent(".invalid-path", isDirectory: true)
            .appendingPathComponent("rejected", isDirectory: false)
    }

    nonisolated private var documentsDirectory: URL {
        fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    nonisolated private func spaceDirectory(for space: VaultSpaceKind) -> URL {
        vaultStorageRootDirectory.appendingPathComponent(directoryName(for: space), isDirectory: true)
    }

    nonisolated private func directoryName(for space: VaultSpaceKind) -> String {
        switch space {
        case .spaceA: return "Space_A"
        case .spaceB: return "Space_B"
        }
    }
}

private struct ImportedMediaMetadata {
    let originalCapturedAt: Date?
    let locationLatitude: Double?
    let locationLongitude: Double?
    var videoDuration: Double? = nil

    static let empty = ImportedMediaMetadata(
        originalCapturedAt: nil,
        locationLatitude: nil,
        locationLongitude: nil
    )
}

private enum ImportedMediaMetadataExtractor {
    static func metadata(forFileAt url: URL, mediaKind: MediaKind) async -> ImportedMediaMetadata {
        switch mediaKind {
        case .photo, .livePhoto:
            return metadataFromImageSource(CGImageSourceCreateWithURL(url as CFURL, nil))
        case .video:
            return await metadataFromVideo(url: url)
        }
    }

    private static func metadataFromImageSource(_ imageSource: CGImageSource?) -> ImportedMediaMetadata {
        guard let imageSource,
              let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any] else {
            return .empty
        }

        let gpsDictionary = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any]
        let latitude = coordinate(
            value: gpsDictionary?[kCGImagePropertyGPSLatitude] as? NSNumber,
            reference: gpsDictionary?[kCGImagePropertyGPSLatitudeRef] as? String,
            positiveReference: "N"
        )
        let longitude = coordinate(
            value: gpsDictionary?[kCGImagePropertyGPSLongitude] as? NSNumber,
            reference: gpsDictionary?[kCGImagePropertyGPSLongitudeRef] as? String,
            positiveReference: "E"
        )

        let exifDictionary = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiffDictionary = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let originalCapturedAt = parseMetadataDate(
            exifDictionary?[kCGImagePropertyExifDateTimeOriginal] as? String
            ?? tiffDictionary?[kCGImagePropertyTIFFDateTime] as? String
        )

        return ImportedMediaMetadata(
            originalCapturedAt: originalCapturedAt,
            locationLatitude: latitude,
            locationLongitude: longitude
        )
    }

    private static func metadataFromVideo(url: URL) async -> ImportedMediaMetadata {
        let asset = AVURLAsset(url: url)
        let duration = try? await asset.load(.duration).seconds
        let videoDuration = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        var originalCapturedAt: Date?
        var latitude: Double?
        var longitude: Double?

        do {
            let commonMetadata = try await asset.load(.commonMetadata)
            if let creationDateItem = commonMetadata.first(where: { $0.commonKey == .commonKeyCreationDate }),
               let creationDate = try? await creationDateItem.load(.dateValue) {
                originalCapturedAt = creationDate
            }

            let metadataFormats = try await asset.load(.availableMetadataFormats)
            for format in metadataFormats {
                let metadataItems = try await asset.loadMetadata(for: format)
                for item in metadataItems {
                    if item.identifier == .quickTimeMetadataLocationISO6709,
                       let iso6709 = try? await item.load(.stringValue),
                       let coordinates = parseISO6709Location(iso6709) {
                        latitude = coordinates.latitude
                        longitude = coordinates.longitude
                    } else if originalCapturedAt == nil,
                              let dateValue = try? await item.load(.dateValue) {
                        originalCapturedAt = dateValue
                    }
                }
            }
        } catch {
            return ImportedMediaMetadata(originalCapturedAt: originalCapturedAt, locationLatitude: latitude, locationLongitude: longitude, videoDuration: videoDuration)
        }

        return ImportedMediaMetadata(
            originalCapturedAt: originalCapturedAt,
            locationLatitude: latitude,
            locationLongitude: longitude,
            videoDuration: videoDuration
        )
    }

    private static func coordinate(value: NSNumber?, reference: String?, positiveReference: String) -> Double? {
        guard let value else { return nil }
        let sign = (reference?.uppercased() == positiveReference) ? 1.0 : -1.0
        return value.doubleValue * sign
    }

    private static func parseMetadataDate(_ rawValue: String?) -> Date? {
        guard let rawValue else { return nil }
        return metadataDateFormatter.date(from: rawValue)
    }

    private static func parseISO6709Location(_ rawValue: String) -> (latitude: Double, longitude: Double)? {
        let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.count >= 7 else { return nil }

        let stripped = normalized
            .replacingOccurrences(of: "/", with: "")
            .replacingOccurrences(of: "+", with: " +")
            .replacingOccurrences(of: "-", with: " -")
            .trimmingCharacters(in: .whitespaces)

        let parts = stripped.split(separator: " ").map(String.init).filter { !$0.isEmpty }
        guard parts.count >= 2,
              let latitude = Double(parts[0]),
              let longitude = Double(parts[1]) else {
            return nil
        }

        return (latitude, longitude)
    }

    private static let metadataDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter
    }()
}
