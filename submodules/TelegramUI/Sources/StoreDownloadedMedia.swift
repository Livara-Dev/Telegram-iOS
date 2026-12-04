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

private func appSpecificAssetCollection() -> Signal<PHAssetCollection, NoError> {
    return Signal { subscriber in
        let fetchOption = PHFetchOptions()
        let albumName = "Telegram"
        fetchOption.predicate = NSPredicate(format: "title == '" + albumName + "'")
        
        let fetchResult = PHAssetCollection.fetchAssetCollections(
            with: .album,
            subtype: .albumRegular,
            options: fetchOption)
        
        if let collection = fetchResult.firstObject {
            subscriber.putNext(collection)
            subscriber.putCompletion()
        } else {
            PHPhotoLibrary.shared().performChanges({
                PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: albumName)
            }, completionHandler: { success, error in
                if let error = error {
                    Logger.shared.log("appSpecificAssetCollection", "error: \(error)")
                }
                
                if success {
                    let fetchResult = PHAssetCollection.fetchAssetCollections(
                        with: .album,
                        subtype: .albumRegular,
                        options: fetchOption)
                    if let collection = fetchResult.firstObject {
                        subscriber.putNext(collection)
                        subscriber.putCompletion()
                    }
                }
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
                return configuration.photo && messagePhotoForSaving(message)?.media.id == mediaId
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
                    let temp = assetType == .video ? TempBox.shared.tempFile(fileName: filename) : nil
                    if let temp {
                        do { try FileManager.default.copyItem(atPath: data.path, toPath: temp.path) }
                        catch {
                            TempBox.shared.dispose(temp)
                            subscriber.putCompletion()
                            return EmptyDisposable
                        }
                    }
                    let assetURL = temp.map { URL(fileURLWithPath: $0.path) } ?? url
                    PHPhotoLibrary.shared().performChanges({
                        let asset = PHAssetCreationRequest.forAsset()
                        asset.addResource(with: assetType, fileURL: assetURL, options: options)
                        asset.creationDate = creationDate
                        if let placeholder = asset.placeholderForCreatedAsset {
                            PHAssetCollectionChangeRequest(for: collection)?.addAssets([placeholder] as NSArray)
                        }
                    }, completionHandler: { _, _ in
                        if let temp { TempBox.shared.dispose(temp) }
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
    
    private let appSpecificAssetCollectionValue: Promise<PHAssetCollection>
    private let storeSettings = Promise<MediaAutoDownloadSettings>()
    
    init(queue: Queue, postbox: Postbox, accountManager: AccountManager<TelegramAccountManagerTypes>) {
        self.queue = queue
        self.postbox = postbox
        
        self.appSpecificAssetCollectionValue = Promise(initializeOnFirstAccess: appSpecificAssetCollection())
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
    
    func store(_ media: AnyMediaReference, timestamp: Int32, peerId: EnginePeer.Id) {
        guard let id = media.media.id else {
            return
        }
        if self.storeContexts[id] == nil {
            let context = DownloadedMediaStoreContext(queue: self.queue)
            self.storeContexts[id] = context
            let appSpecificAssetCollectionValue = self.appSpecificAssetCollectionValue
            context.start(postbox: self.postbox, collection: deferred { appSpecificAssetCollectionValue.get() }, peerId: peerId, timestamp: timestamp, media: media, completed: { [weak self, weak context] in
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
