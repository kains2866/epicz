import Foundation
@preconcurrency import Photos

protocol LibraryDeletionProviding {
    /// Completes on the main queue after the system transaction finishes.
    func delete(_ items: [LibraryImageItem], completion: @escaping (Result<Void, LibraryDeletionError>) -> Void)
}

enum LibraryDeletionError: LocalizedError {
    case permission, changed, unsupported, cancelled, failed

    var errorDescription: String? {
        switch self {
        case .permission:
            return L10n.t("photoLibrary.delete.permission", "Allow Photos access in System Settings, then try again.")
        case .changed:
            return L10n.t("photoLibrary.delete.changed", "The selection changed or a photo is no longer available. Review your selection and try again.")
        case .unsupported:
            return L10n.t("photoLibrary.delete.unsupported", "Photos cannot delete at least one of these photos. Review your selection and try again.")
        case .cancelled: return nil
        case .failed:
            return L10n.t("photoLibrary.delete.failed", "Photos could not complete the deletion. Try again or check the selection in Photos.")
        }
    }
}

protocol LibraryDeletionAccess: Sendable {
    associatedtype Asset
    var status: PHAuthorizationStatus { get }
    func fetch(ids: [String]) -> [Asset]
    func version(of asset: Asset) -> LibraryImageItem
    func canDelete(_ asset: Asset) -> Bool
    func transact(_ changes: @escaping () throws -> Void) throws
    func delete(_ assets: [Asset])
}

struct PhotoKitLibraryDeletionAccess: LibraryDeletionAccess {
    var status: PHAuthorizationStatus { PHPhotoLibrary.authorizationStatus(for: .readWrite) }

    func fetch(ids: [String]) -> [PHAsset] {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: visibleLibraryImageOptions())
        return (0..<assets.count).map { assets.object(at: $0) }
    }

    func version(of asset: PHAsset) -> LibraryImageItem {
        LibraryImageItem(id: asset.localIdentifier, pixelSize: CGSize(width: asset.pixelWidth, height: asset.pixelHeight),
                         modificationDate: asset.modificationDate)
    }

    func canDelete(_ asset: PHAsset) -> Bool { asset.canPerform(.delete) }

    func transact(_ changes: @escaping () throws -> Void) throws {
        var validationError: Error?
        try PHPhotoLibrary.shared().performChangesAndWait {
            do { try changes() } catch { validationError = error }
        }
        if let validationError { throw validationError }
    }

    func delete(_ assets: [PHAsset]) { PHAssetChangeRequest.deleteAssets(assets as NSArray) }
}

struct SystemPhotoLibraryDeletion<Access: LibraryDeletionAccess>: LibraryDeletionProviding {
    let access: Access

    func delete(_ items: [LibraryImageItem], completion: @escaping (Result<Void, LibraryDeletionError>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result: Result<Void, LibraryDeletionError>
            do {
                _ = try checkedAssets(items)
                try access.transact {
                    let current = try checkedAssets(items)
                    access.delete(current)
                }
                result = .success(())
            } catch let error as LibraryDeletionError {
                result = .failure(error)
            } catch {
                let native = error as NSError
                let code = native.domain == PHPhotosErrorDomain ? PHPhotosError.Code(rawValue: native.code) : nil
                switch code {
                case .userCancelled: result = .failure(.cancelled)
                case .accessRestricted, .accessUserDenied: result = .failure(.permission)
                case .requestNotSupportedForAsset, .changeNotSupported: result = .failure(.unsupported)
                case .identifierNotFound: result = .failure(.changed)
                default: result = .failure(hasAccess ? .failed : .permission)
                }
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    private var hasAccess: Bool {
        let status = access.status
        return status == .authorized || status == .limited
    }

    private func checkedAssets(_ items: [LibraryImageItem]) throws -> [Access.Asset] {
        guard hasAccess else { throw LibraryDeletionError.permission }
        let ids = items.map(\.id)
        guard !ids.isEmpty, !ids.contains(""), Set(ids).count == ids.count else { throw LibraryDeletionError.changed }
        let fetched = access.fetch(ids: ids)
        guard hasAccess else { throw LibraryDeletionError.permission }
        guard fetched.count == items.count else { throw LibraryDeletionError.changed }
        var byID: [String: (LibraryImageItem, Access.Asset)] = [:]
        for asset in fetched {
            let version = access.version(of: asset)
            byID[version.id] = (version, asset)
        }
        let checked = try items.map { expected in
            guard let (version, asset) = byID[expected.id], version == expected else { throw LibraryDeletionError.changed }
            return asset
        }
        let canDeleteAll = checked.allSatisfy(access.canDelete)
        guard hasAccess else { throw LibraryDeletionError.permission }
        guard canDeleteAll else { throw LibraryDeletionError.unsupported }
        return checked
    }
}
