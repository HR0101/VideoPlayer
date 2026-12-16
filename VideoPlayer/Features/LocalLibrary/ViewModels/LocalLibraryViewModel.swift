import Foundation
import SwiftUI

@MainActor
final class LocalLibraryViewModel: ObservableObject {
    @Published var albums: [String] = []

    private let rootDirectory: URL
    private let trashDirectory: URL
    private let originalAlbumAttributeKey = "jp.co.yourapp.originalAlbum"

    init() {
        let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        rootDirectory = documentsPath.appendingPathComponent("VideoAlbums")
        trashDirectory = rootDirectory.appendingPathComponent("ごみ箱")

        try? FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true, attributes: nil)
        try? FileManager.default.createDirectory(at: trashDirectory, withIntermediateDirectories: true, attributes: nil)

        loadAlbums()
        // Mac から保存した動画が入ったら，アルバムの一覧を読み直す（「Macから保存」ができたとき）。
        importObserver = NotificationCenter.default.addObserver(
            forName: Self.didImportNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.loadAlbums() }
        }
    }

    private var importObserver: NSObjectProtocol?

    // MARK: - Album Management
    func loadAlbums() {
        do {
            let contents = try FileManager.default.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            self.albums = contents.filter { $0.hasDirectoryPath && $0.lastPathComponent != "ごみ箱" }.map { $0.lastPathComponent }.sorted()
        } catch {
            print("Error loading albums: \(error)")
        }
    }

    func createAlbum(name: String) {
        guard !name.isEmpty, name != "ごみ箱" else { return }
        let albumURL = rootDirectory.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: albumURL.path) {
            do {
                try FileManager.default.createDirectory(at: albumURL, withIntermediateDirectories: true, attributes: nil)
                loadAlbums()
            } catch {
                print("Error creating album: \(error)")
            }
        }
    }

    func deleteAlbum(name: String) {
        let albumURL = rootDirectory.appendingPathComponent(name)
        do {
            try FileManager.default.removeItem(at: albumURL)
            loadAlbums()
        } catch {
            print("Error deleting album: \(error)")
        }
    }

    // MARK: - Video Fetching
    func fetchVideos(for albumType: AlbumType) async -> [URL] {
        let rootDir   = rootDirectory
        let trashDir  = trashDirectory
        let albumList = albums
        return await Task.detached(priority: .userInitiated) {
            var videoURLs: [URL] = []
            do {
                switch albumType {
                case .all:
                    for albumName in albumList {
                        let albumURL = rootDir.appendingPathComponent(albumName)
                        videoURLs.append(contentsOf: try FileManager.default.contentsOfDirectory(at: albumURL, includingPropertiesForKeys: nil))
                    }
                case .trash:
                    videoURLs = try FileManager.default.contentsOfDirectory(at: trashDir, includingPropertiesForKeys: nil)
                case .user(let albumName):
                    let albumURL = rootDir.appendingPathComponent(albumName)
                    videoURLs = try FileManager.default.contentsOfDirectory(at: albumURL, includingPropertiesForKeys: nil)
                }
            } catch {
                print("Error fetching videos for \(albumType): \(error)")
                return []
            }
            return videoURLs.filter { url in
                let ext = url.pathExtension.lowercased()
                return (ext == "mov" || ext == "mp4") && !url.lastPathComponent.hasPrefix(".")
            }
        }.value
    }

    // MARK: - Mac から保存した動画

    /// Mac から「このアプリに保存」した動画を入れるアルバム。
    static let downloadsAlbumName = "Macから保存"
    /// 取り込んだら流す（オフラインのタブのアルバムの一覧を読み直す）。
    static let didImportNotification = Notification.Name("LocalLibraryDidImport")

    /// ダウンロードした動画を，`Documents/VideoAlbums/Macから保存/` へ移す（同じ名前があれば「名前 (2)」にする）。
    /// 送り受けの後始末から呼ぶので，画面の状態には触れず，通知だけを流す。
    nonisolated static func importDownloadedVideo(at file: URL, filename: String) throws -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let album = documents.appendingPathComponent("VideoAlbums").appendingPathComponent(downloadsAlbumName)
        try FileManager.default.createDirectory(at: album, withIntermediateDirectories: true)
        let name = (filename as NSString).lastPathComponent
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension.isEmpty ? "mp4" : (name as NSString).pathExtension
        var destination = album.appendingPathComponent("\(base).\(ext)")
        var counter = 2
        while FileManager.default.fileExists(atPath: destination.path) {
            destination = album.appendingPathComponent("\(base) (\(counter)).\(ext)")
            counter += 1
        }
        try FileManager.default.moveItem(at: file, to: destination)
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: didImportNotification, object: nil)
        }
        return destination
    }

    // MARK: - Video Operations
    func importVideos(from urls: [URL], to albumName: String) async {
        let albumURL = rootDirectory.appendingPathComponent(albumName)
        createAlbum(name: albumName)

        for url in urls {
            let shouldStopAccessing = url.startAccessingSecurityScopedResource()
            defer { if shouldStopAccessing { url.stopAccessingSecurityScopedResource() } }

            do {
                let originalFileName = url.lastPathComponent
                var destinationURL = albumURL.appendingPathComponent(originalFileName)
                var counter = 2

                while FileManager.default.fileExists(atPath: destinationURL.path) {
                    let fileNameWithoutExtension = url.deletingPathExtension().lastPathComponent
                    let fileExtension = url.pathExtension
                    let newFileName = "\(fileNameWithoutExtension) (\(counter)).\(fileExtension)"
                    destinationURL = albumURL.appendingPathComponent(newFileName)
                    counter += 1
                }

                try FileManager.default.copyItem(at: url, to: destinationURL)

            } catch {
                print("Error importing video: \(error.localizedDescription)")
            }
        }
    }

    func moveVideoToTrash(url: URL) {
        do {
            let originalAlbum = url.deletingLastPathComponent().lastPathComponent
            if originalAlbum != "ごみ箱" {
                try setExtendedAttribute(at: url, name: originalAlbumAttributeKey, value: originalAlbum)
            }

            let destinationURL = trashDirectory.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: destinationURL)
        } catch {
            print("Error moving video to trash: \(error)")
        }
    }

    func restoreVideoFromTrash(url: URL) {
        do {
            let originalAlbum = try getExtendedAttribute(at: url, name: originalAlbumAttributeKey)
            let destinationAlbumName = originalAlbum ?? "マイアルバム"
            createAlbum(name: destinationAlbumName)

            let destinationURL = rootDirectory.appendingPathComponent(destinationAlbumName).appendingPathComponent(url.lastPathComponent)

            try FileManager.default.moveItem(at: url, to: destinationURL)
        } catch {
            print("Error restoring video: \(error)")
        }
    }

    func deletePermanently(url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            print("Error deleting video permanently: \(error)")
        }
    }

    func emptyTrash() async {
        let trashItems = await fetchVideos(for: .trash)
        for item in trashItems { deletePermanently(url: item) }
    }

    // MARK: - Extended Attribute Helpers
    private func setExtendedAttribute(at url: URL, name: String, value: String) throws {
        guard let valueData = value.data(using: .utf8) else { return }
        let result = valueData.withUnsafeBytes {
            setxattr(url.path, name, $0.baseAddress, valueData.count, 0, 0)
        }
        if result == -1 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Failed to set extended attribute."])
        }
    }

    private func getExtendedAttribute(at url: URL, name: String) throws -> String? {
        let size = getxattr(url.path, name, nil, 0, 0, 0)
        if size == -1 {
            if errno == ENOATTR { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Failed to get extended attribute."])
        }
        if size == 0 { return "" }

        var buffer = [UInt8](repeating: 0, count: size)
        let readBytes = getxattr(url.path, name, &buffer, size, 0, 0)
        if readBytes == -1 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Failed to get extended attribute."])
        }
        return String(bytes: buffer.prefix(readBytes), encoding: .utf8)
    }
}
