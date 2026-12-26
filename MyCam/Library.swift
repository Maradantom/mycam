import Photos
import UniformTypeIdentifiers

/// Enregistrement et lecture des originaux dans l'app Photos.
enum Library {
    static func authorize() async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        return status == .authorized || status == .limited
    }

    static func savePhoto(raw: Data?, processed: Data?) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            if let processed {
                request.addResource(with: .photo, data: processed, options: nil)
                if let raw { request.addResource(with: .alternatePhoto, data: raw, options: nil) }
            } else if let raw {
                request.addResource(with: .photo, data: raw, options: nil)
            }
        }
    }

    static func saveVideo(_ url: URL) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            let options = PHAssetResourceCreationOptions()
            options.shouldMoveFile = true
            PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: options)
        }
    }

    /// Copie l'original dans un fichier temporaire. Le DNG passe avant le HEIF s'il existe.
    static func original(of identifier: String) async throws -> (url: URL, isVideo: Bool) {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject else {
            throw LUTError("Autorise l'accès à cette photo dans Réglages > Confidentialité > Photos.")
        }
        let resources = PHAssetResource.assetResources(for: asset)
        let isVideo = asset.mediaType == .video
        let raw = resources.first { UTType($0.uniformTypeIdentifier)?.conforms(to: .rawImage) == true }
        let main = resources.first { $0.type == (isVideo ? .video : .photo) }
        guard let resource = isVideo ? main : (raw ?? main) else { throw LUTError("Original introuvable.") }
        let ext = (resource.originalFilename as NSString).pathExtension
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + ext)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        try await PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options)
        return (url, isVideo)
    }
}
