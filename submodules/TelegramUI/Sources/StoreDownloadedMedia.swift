// Modified for AyuGram iOS on 2026-12-04.
import Foundation
import ImageIO
import UniformTypeIdentifiers
import SwiftSignalKit
import TelegramCore
import Postbox
import Photos
import TelegramUIPreferences
import AccountContext

private func appSpecificAssetCollection() -> Signal<PHAssetCollection?, NoError> {
    return Signal { subscriber in
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "title == %@", "Telegram")
        options.fetchLimit = 1
        let lookup = {
            PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: options).firstObject
        }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .denied || status == .restricted {
            subscriber.putNext(nil)
            subscriber.putCompletion()
        } else if let album = lookup() {
            subscriber.putNext(album)
            subscriber.putCompletion()
        } else {
            PHPhotoLibrary.shared().performChanges({
                PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: "Telegram")
            }, completionHandler: { success, _ in
                subscriber.putNext(success ? lookup() : nil)
                subscriber.putCompletion()
            })
        }
        return EmptyDisposable
    }
}

private final class DownloadedMediaStoreContext {
    private let queue: Queue
    private var disposable: Disposable?
    
    init(queue: Queue) {
        self.queue = queue
    }
    
    deinit {
        self.disposable?.dispose()
    }
    
    func start(postbox: Postbox, collection: Signal<PHAssetCollection, NoError>, peerId: EnginePeer.Id, timestamp: Int32, media: AnyMediaReference, completed: @escaping () -> Void) {
        guard case let .message(reference, _) = media, let id = reference.id, id.peerId == peerId,
              let mediaId = media.media.id else { completed(); return }

        let resource: TelegramMediaResource
        let assetType: PHAssetResourceType
        if let image = media.media as? TelegramMediaImage, let largest = largestImageRepresentation(image.representations) {
            resource = largest.resource
            assetType = .photo
        } else if let file = media.media as? TelegramMediaFile {
            resource = file.resource
            assetType = file.isVideo ? .video : .photo
        } else {
            completed()
            return
        }

        // An exception changes the Photos preference for this chat. The message
        // and peer permissions apply to exceptions just as they do to defaults.
        let permitted = postbox.transaction { transaction -> Bool in
            guard id.namespace == Namespaces.Message.Cloud, let message = transaction.getMessage(id),
                  message.flags.contains(.Incoming), !message.isSelfExpiring, !message.isCopyProtected(),
                  message.restrictedContentAttribute == nil, message.media.contains(where: { $0.id == mediaId }),
                  let peer = transaction.getPeer(peerId).map(EnginePeer.init) else { return false }
            let peerType: MediaAutoSaveSettings.PeerType
            switch peer {
            case .user:
                if let cached = transaction.getPeerCachedData(peerId: peerId) as? CachedUserData,
                   cached.flags.contains(.copyProtectionEnabled) || cached.flags.contains(.myCopyProtectionEnabled) { return false }
                peerType = .users
            case .legacyGroup:
                peerType = .groups
            case let .channel(channel):
                if case .broadcast = channel.info { peerType = .channels } else { peerType = .groups }
            case .secretChat, .community:
                return false
            }
            let settings = transaction.getPreferencesEntry(key: ApplicationSpecificPreferencesKeys.mediaAutoSaveSettings)?.get(MediaAutoSaveSettings.self) ?? .default
            let configuration = settings.exceptions.first(where: { $0.id == peerId })?.configuration ?? settings.configurations[peerType] ?? .default
            if assetType == .photo {
                return configuration.photo && messagePhotoForSaving(message)?.resource.id == resource.id
            }
            guard let file = media.media as? TelegramMediaFile, let size = file.size else { return false }
            return configuration.video && size <= configuration.maximumVideoSize
        }
        let queue = self.queue
        self.disposable = (permitted
        |> mapToSignal { allowed -> Signal<(PHAssetCollection, MediaResourceData), NoError> in
            guard allowed else { return .complete() }
            return combineLatest(collection |> take(1), postbox.mediaBox.resourceData(resource) |> filter { $0.complete } |> take(1))
        }
        |> mapToSignal { collection, data -> Signal<Never, NoError> in
            // A download can outlive an edit, a deletion or a settings change.
            return permitted |> filter { $0 } |> deliverOn(queue)
            |> mapToSignal { _ in
                let url = URL(fileURLWithPath: data.path)
                let options = PHAssetResourceCreationOptions()
                let filename: String
                if assetType == .photo {
                    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0,
                          let identifier = CGImageSourceGetType(source) else { return .complete() }
                    options.uniformTypeIdentifier = identifier as String
                    if media.media is TelegramMediaImage {
                        filename = "telegram-photo-\(mediaId.namespace)-\(mediaId.id).jpg"
                    } else {
                        let ext = UTType(identifier as String)?.preferredFilenameExtension ?? "img"
                        filename = "telegram-image-file-\(mediaId.namespace)-\(mediaId.id).\(ext)"
                    }
                } else {
                    filename = "telegram-video-\(mediaId.namespace)-\(mediaId.id).mov"
                }
                options.originalFilename = filename
                let creationDate = Date(timeIntervalSince1970: TimeInterval(timestamp))
                let fetch = PHFetchOptions()
                fetch.predicate = NSPredicate(format: "creationDate == %@", creationDate as CVarArg)
                var exists = false
                PHAsset.fetchAssets(in: collection, options: fetch).enumerateObjects { asset, _, stop in
                    if PHAssetResource.assetResources(for: asset).contains(where: { $0.originalFilename == filename }) {
                        exists = true
                        stop.pointee = true
                    }
                }
                guard !exists else { return .complete() }

                return Signal { subscriber in
                    if assetType == .video, let file = media.media as? TelegramMediaFile {
                        options.uniformTypeIdentifier = UTType(mimeType: file.mimeType)?.identifier ?? UTType.quickTimeMovie.identifier
                    }
                    PHPhotoLibrary.shared().performChanges({
                        let asset = PHAssetCreationRequest.forAsset()
                        asset.addResource(with: assetType, fileURL: url, options: options)
                        asset.creationDate = creationDate
                        if let placeholder = asset.placeholderForCreatedAsset {
                            PHAssetCollectionChangeRequest(for: collection)?.addAssets([placeholder] as NSArray)
                        }
                    }, completionHandler: { _, _ in
                        subscriber.putCompletion()
                    })
                    return EmptyDisposable
                }
            }
        }
        |> deliverOn(queue)).startStrict(completed: completed)
    }
}

private final class DownloadedMediaStoreManagerPrivateImpl {
    private let queue: Queue
    private let postbox: Postbox
    
    private var nextId: Int32 = 1
    private var storeContexts: [MediaId: DownloadedMediaStoreContext] = [:]
    
    private var albumRequest: Promise<PHAssetCollection?>?
    private let storeSettings = Promise<MediaAutoDownloadSettings>()
    
    init(queue: Queue, postbox: Postbox, accountManager: AccountManager<TelegramAccountManagerTypes>) {
        self.queue = queue
        self.postbox = postbox
        
        self.storeSettings.set(accountManager.sharedData(keys: [ApplicationSpecificSharedDataKeys.automaticMediaDownloadSettings])
        |> map { sharedData -> MediaAutoDownloadSettings in
            if let settings = sharedData.entries[ApplicationSpecificSharedDataKeys.automaticMediaDownloadSettings]?.get(MediaAutoDownloadSettings.self) {
                return settings
            } else {
                return .defaultSettings
            }
        })
    }
    
    deinit {
        assert(self.queue.isCurrent())
    }
    
    private func takeNextId() -> Int32 {
        let nextId = self.nextId
        self.nextId += 1
        return nextId
    }
    
    private func album() -> Signal<PHAssetCollection, NoError> {
        return deferred { [weak self] in
            guard let self else { return .complete() }
            let request: Promise<PHAssetCollection?>
            if let pending = self.albumRequest {
                request = pending
            } else {
                // Share album creation across a burst of downloads. Re-query it
                // on later saves if permission changes or the user deletes it.
                let lookup = appSpecificAssetCollection() |> deliverOn(self.queue)
                |> afterNext { [weak self] _ in self?.albumRequest = nil }
                request = Promise(initializeOnFirstAccess: lookup)
                self.albumRequest = request
            }
            return request.get() |> take(1) |> mapToSignal { album in
                guard let album else { return .complete() }
                return .single(album)
            }
        } |> runOn(self.queue)
    }

    func store(_ media: AnyMediaReference, timestamp: Int32, peerId: EnginePeer.Id) {
        guard let id = media.media.id else {
            return
        }
        if self.storeContexts[id] == nil {
            let context = DownloadedMediaStoreContext(queue: self.queue)
            self.storeContexts[id] = context
            context.start(postbox: self.postbox, collection: self.album(), peerId: peerId, timestamp: timestamp, media: media, completed: { [weak self, weak context] in
                guard let strongSelf = self, let context = context else {
                    return
                }
                assert(strongSelf.queue.isCurrent())
                if strongSelf.storeContexts[id] === context {
                    strongSelf.storeContexts.removeValue(forKey: id)
                }
            })
        }
    }
}

final class DownloadedMediaStoreManagerImpl: DownloadedMediaStoreManager {
    private let queue = Queue()
    private let postbox: Postbox
    private let impl: QueueLocalObject<DownloadedMediaStoreManagerPrivateImpl>
    
    init(postbox: Postbox, accountManager: AccountManager<TelegramAccountManagerTypes>) {
        let queue = self.queue
        self.postbox = postbox
        self.impl = QueueLocalObject(queue: queue, generate: {
            return DownloadedMediaStoreManagerPrivateImpl(queue: queue, postbox: postbox, accountManager: accountManager)
        })
    }
    
    func store(_ media: AnyMediaReference, timestamp: Int32, peerId: EnginePeer.Id) {
        self.impl.with { impl in
            impl.store(media, timestamp: timestamp, peerId: peerId)
        }
    }
    
    func runTasks() {
        let _ = (self.postbox.transaction({ transaction -> [(index: Int32, message: Message, mediaId: MediaId)] in
            return _internal_getSynchronizeAutosaveItemOperations(transaction: transaction)
        })
        |> deliverOnMainQueue).startStandalone(next: { [weak self] items in
            guard let self else {
                return
            }
            for item in items {
                for media in item.message.effectiveMedia {
                    if let id = media.id, id == item.mediaId {
                        self.store(.message(message: MessageReference(item.message), media: media), timestamp: item.message.timestamp, peerId: item.message.id.peerId)
                        break
                    }
                }
            }
            
            let _ = self.postbox.transaction({ transaction -> Void in
                return _internal_removeSyncrhonizeAutosaveItemOperations(transaction: transaction, indices: items.map(\.index))
            }).startStandalone()
        })
    }
}
