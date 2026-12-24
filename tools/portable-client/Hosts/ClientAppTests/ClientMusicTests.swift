@testable import ClientApp
import Foundation
import IsolatedProcess
import PlatformServices
import Postbox
import SwiftSignalKit
import TelegramCore
import XCTest

final class ClientMusicTests: XCTestCase {
    private let samples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../app/assets/sample").standardized

    override func tearDown() { Platform.install(Platform.headless()) }

    private func attach(_ song: URL, to peer: PeerId, _ sample: SampleApp) throws {
        sample.app.main?.open(PeerAndThreadId(peerId: peer, threadId: nil))
        try sample.settle("the chat") { sample.history?.peerId == peer && sample.shows("draft") }
        XCTAssertEqual(sample.app.window?.emitted?("dropped", [[.string(song.path)]]), true)
        try sample.settle("the song") { sample.app.window?.value("attached").asList?.first?.fields?["ready"] == true }
        try sample.tap("send")
    }

    private func sent(to peer: PeerId, _ sample: SampleApp) -> TelegramMediaFile? {
        first(sample.account.postbox.transaction { transaction -> TelegramMediaFile? in
            var song: TelegramMediaFile?
            transaction.withAllMessages(peerId: peer, namespace: Namespaces.Message.Local) { message in
                song = message.media.first as? TelegramMediaFile ?? song
                return true
            }
            return song
        }) ?? nil
    }

    func testAGroupThatForbidsMusicRefusesASong() throws {
        let sample = try SampleApp(self, opensSettings: false), quiet = SamplePeers.channel(9, nil, banned: [.banSendMusic])
        _ = first(sample.account.postbox.transaction { $0.updatePeersInternal([quiet]) { $1 } })
        try attach(samples.appendingPathComponent("music.mp3"), to: quiet.id, sample)
        try sample.settle("the reason") { sample.dialog == sample.app.strings.localized("Channel.Persmission.Denied.SendMusic.DefaultRestrictedText") }
        XCTAssertEqual(sample.app.window?.value("attached").asList?.count, 1)
        XCTAssertNil(sent(to: quiet.id, sample))
    }

    func testASongWithoutTagsShowsItsFileName() throws {
        let sample = try SampleApp(self, opensSettings: false), mira = ClientSample.people[0].peer.id
        try attach(samples.appendingPathComponent("music.mp3"), to: mira, sample)
        try sample.settle("the name") { sample.texts().contains("music.mp3") }
        XCTAssertEqual(sent(to: mira, sample)?.isMusic, true)
    }

    #if os(Linux)
    func testTheHelpersReadATaggedSongAndItsCover() throws {
        Platform.install(Platform.headless(isolatedHelpers: ProcessIsolatedBackend(directory: URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent())))
        func size(_ count: Int) -> Data { Data([21, 14, 7, 0].map { UInt8(truncatingIfNeeded: count >> $0) & 0x7F }) }
        func frame(_ name: String, _ body: Data) -> Data { Data(name.utf8) + size(body.count) + [0, 0] + body }
        let picture = try Data(contentsOf: samples.appendingPathComponent("photo.jpg")), sound = try Data(contentsOf: samples.appendingPathComponent("music.mp3"))
        let tags = frame("TIT2", Data("\u{3}Утро".utf8)) + frame("TPE1", Data("\u{3}Alex Ray".utf8)) + frame("APIC", Data("\u{3}image/jpeg\u{0}\u{3}\u{0}".utf8) + picture)
        let song = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp3")
        try (Data("ID3".utf8) + [4, 0, 0] + size(tags.count) + tags + sound).write(to: song)
        defer { try? FileManager.default.removeItem(at: song) }
        XCTAssertEqual(Platform.current.mediaFiles.artwork(path: song.path), picture)
        let sample = try SampleApp(self, opensSettings: false), mira = ClientSample.people[0].peer.id
        try attach(song, to: mira, sample)
        try sample.settle("the title") { sample.texts().contains("Утро") && sample.texts().contains("Alex Ray") }
        let music = try XCTUnwrap(sent(to: mira, sample)), cover = try XCTUnwrap(music.previewRepresentations.first).dimensions
        XCTAssertEqual(music.attributes, [.FileName(fileName: song.lastPathComponent), .Audio(isVoice: false, duration: 1, title: "Утро", performer: "Alex Ray", waveform: nil)])
        XCTAssertEqual(max(cover.width, cover.height), 320)
    }
    #endif
}
