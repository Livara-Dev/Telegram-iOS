// SPDX-License-Identifier: GPL-2.0-or-later
import Postbox
import XCTest
@testable import TelegramCore

final class MessagePhotoForSavingTests: XCTestCase {
    private let peerId = PeerId(namespace: Namespaces.Peer.CloudUser, id: ._internalFromInt64Value(17))

    private func message(_ media: Media, flags: MessageFlags = [.Incoming], attributes: [MessageAttribute] = []) -> Message {
        let bot = TelegramUser(id: self.peerId, accessHash: .personal(10), firstName: "Photo bot", lastName: nil,
            username: nil, phone: nil, photo: [], botInfo: BotUserInfo(flags: [], inlinePlaceholder: nil),
            restrictionInfo: nil, flags: [], emojiStatus: nil, usernames: [], storiesHidden: nil, nameColor: nil,
            backgroundEmojiId: nil, profileColor: nil, profileBackgroundEmojiId: nil, subscriberCount: nil, verificationIconFileId: nil)
        return Message(stableId: 1, stableVersion: 1, id: MessageId(peerId: self.peerId, namespace: Namespaces.Message.Cloud, id: 1),
            globallyUniqueId: nil, groupingKey: nil, groupInfo: nil, threadId: nil, timestamp: 1, flags: flags, tags: [], globalTags: [],
            localTags: [], customTags: [], forwardInfo: nil, author: bot, text: "", attributes: attributes, media: [media],
            peers: SimpleDictionary([self.peerId: bot]), associatedMessages: SimpleDictionary(), associatedMessageIds: [], associatedMedia: [:], associatedThreadInfo: nil, associatedStories: [:])
    }

    private func file(_ mimeType: String) -> TelegramMediaFile {
        let id = MediaId(namespace: Namespaces.Media.CloudFile, id: 12)
        let resource = CloudDocumentMediaResource(datacenterId: 1, fileId: id.id, accessHash: 0, size: 200, fileReference: nil, fileName: nil)
        return TelegramMediaFile(fileId: id, partialReference: nil, resource: resource, previewRepresentations: [], videoThumbnails: [],
            immediateThumbnailData: nil, mimeType: mimeType, size: 200, attributes: [], alternativeRepresentations: [])
    }

    func testUncachedBotPhotoAndImageDocumentKeepTheirMessageReference() {
        let image = TelegramMediaImage(imageId: MediaId(namespace: Namespaces.Media.CloudImage, id: 13), representations: [
            TelegramMediaImageRepresentation(dimensions: PixelDimensions(width: 20, height: 20),
                resource: CloudPhotoSizeMediaResource(datacenterId: 1, photoId: 13, accessHash: 0, sizeSpec: "x", size: 100, fileReference: nil),
                progressiveSizes: [], immediateThumbnailData: nil)
        ], immediateThumbnailData: nil, reference: nil, partialReference: nil, flags: [])
        let attachments: [Media] = [image, self.file("IMAGE/PNG")]
        for attachment in attachments {
            let message = self.message(attachment)
            guard case let .media(.message(source, media), _)? = messagePhotoForSaving(message) else { return XCTFail("Expected the original photo attachment") }
            XCTAssertEqual(source.id, message.id)
            XCTAssertEqual(media.id, attachment.id)
        }
    }

    func testUnsupportedDocumentsAndProtectedOrExpiringPhotosAreExcluded() {
        let image = self.file("image/jpeg")
        XCTAssertNil(messagePhotoForSaving(self.message(self.file("application/pdf"))))
        XCTAssertNil(messagePhotoForSaving(self.message(image, flags: [.Incoming, .CopyProtected])))
        XCTAssertNil(messagePhotoForSaving(self.message(image, attributes: [AutoclearTimeoutMessageAttribute(timeout: viewOnceTimeout, countdownBeginTime: nil)])))
        XCTAssertNil(messagePhotoForSaving(self.message(image, attributes: [AutoremoveTimeoutMessageAttribute(timeout: 3600, countdownBeginTime: nil)])))
    }
}
