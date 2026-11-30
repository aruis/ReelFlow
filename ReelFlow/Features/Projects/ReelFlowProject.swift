import Foundation
import UniformTypeIdentifiers

extension UTType {
    static let reelFlowProject = UTType(exportedAs: "net.ximatai.reelflow.project", conformingTo: .data)
}

struct ReelFlowProject: Codable {
    static let currentVersion = 1

    var version = Self.currentVersion
    let photos: [Photo]
    let settings: RenderTemplate
    let music: Music
    let customShutterSound: ProjectMediaReference?

    struct Photo: Codable {
        let id: UUID
        let media: ProjectMediaReference
    }

    struct Music: Codable {
        let media: ProjectMediaReference?
        let enabled: Bool
        let volume: Double
        let loopEnabled: Bool
    }

    static func read(from url: URL) throws -> Self {
        let project = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        guard project.version == currentVersion,
              (1...RenderTemplate.currentSchemaVersion).contains(project.settings.schemaVersion) else {
            throw ProjectFileError.unsupportedVersion
        }
        let references = project.photos.map(\.media) + [project.music.media, project.customShutterSound].compactMap { $0 }
        guard Set(project.photos.map(\.id)).count == project.photos.count,
              Set(project.photos.map(\.media.path)).count == project.photos.count,
              references.allSatisfy({ $0.path.hasPrefix("/") && !$0.path.utf8.contains(0) }) else {
            throw ProjectFileError.invalidReferences
        }
        return project
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}

enum ProjectFileError: LocalizedError {
    case unsupportedVersion
    case invalidReferences

    var errorDescription: String? {
        switch self {
        case .unsupportedVersion:
            return String(localized: "不支持此项目版本")
        case .invalidReferences:
            return String(localized: "项目中的素材引用无效或重复")
        }
    }
}

struct ProjectMediaReference: Codable {
    let path: String
    let bookmark: Data?

    init(url: URL) {
        path = url.standardizedFileURL.path
        if FileManager.default.fileExists(atPath: path) {
            bookmark = try? url.bookmarkData(
                options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        } else {
            bookmark = nil
        }
    }

    func resolve() -> ProjectMedia {
        let originalURL = URL(fileURLWithPath: path)
        guard let bookmark else {
            return ProjectMedia(reference: self, url: originalURL, isAvailable: Self.isReadable(originalURL))
        }

        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: [.withSecurityScope, .withoutUI, .withoutMounting],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return ProjectMedia(reference: self, url: originalURL, isAvailable: false)
        }

        let scope = ProjectSecurityScope(url)
        guard Self.isReadable(url) else {
            return ProjectMedia(reference: self, url: originalURL, isAvailable: false)
        }
        let updated = isStale ? Self(url: url) : nil
        let normalizedURL = url.standardizedFileURL
        let reference = Self(path: normalizedURL.path, bookmark: updated?.bookmark ?? bookmark)
        return ProjectMedia(reference: reference, url: normalizedURL, isAvailable: true, scope: scope)
    }

    private init(path: String, bookmark: Data?) {
        self.path = path
        self.bookmark = bookmark
    }

    fileprivate static func isReadable(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
        return values?.isRegularFile == true && FileManager.default.isReadableFile(atPath: url.path)
    }
}

struct ProjectMedia {
    let reference: ProjectMediaReference
    let url: URL
    let isAvailable: Bool
    var scope: ProjectSecurityScope? = nil

    init(importing url: URL) {
        let scope = ProjectSecurityScope(url)
        self.init(
            reference: ProjectMediaReference(url: url),
            url: url.standardizedFileURL,
            isAvailable: ProjectMediaReference.isReadable(url),
            scope: scope
        )
    }

    fileprivate init(reference: ProjectMediaReference, url: URL, isAvailable: Bool, scope: ProjectSecurityScope? = nil) {
        self.reference = reference
        self.url = url
        self.isAvailable = isAvailable
        self.scope = scope
    }
}

final class ProjectSecurityScope {
    let url: URL
    private let started: Bool

    init(_ url: URL) {
        self.url = url
        started = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if started {
            url.stopAccessingSecurityScopedResource()
        }
    }
}

struct ProjectPhoto {
    let id: UUID
    let media: ProjectMedia
    var isMissing = false
}
