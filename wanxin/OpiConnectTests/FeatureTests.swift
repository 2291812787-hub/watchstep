import XCTest
@testable import OpiConnect_Watch_App

final class FeatureTests: XCTestCase {

    // MARK: BLEMessage decode (phone -> watch)

    func testDecodeStatus() {
        let m = BLEMessage.decode(Data(#"{"type":"status","bt":76,"bc":true}"#.utf8))
        guard case .status(let bt, let bc) = m else { return XCTFail() }
        XCTAssertEqual(bt, 76)
        XCTAssertTrue(bc)
    }

    func testDecodeMediaState() {
        let m = BLEMessage.decode(Data(#"{"type":"media_state","on":true,"app":"Spotify","t":"Song","ar":"Artist","pl":true,"v":0.5}"#.utf8))
        guard case .mediaState(let s) = m else { return XCTFail() }
        XCTAssertEqual(s.app, "Spotify")
        XCTAssertEqual(s.t, "Song")
        XCTAssertEqual(s.v, 0.5, accuracy: 0.001)
        let off = BLEMessage.decode(Data(#"{"type":"media_state","on":false,"app":"","t":"","ar":"","pl":false,"v":0}"#.utf8))
        guard case .mediaState(let s2) = off else { return XCTFail() }
        XCTAssertFalse(s2.on)
    }

    func testDecodeFindphoneState() {
        let m = BLEMessage.decode(Data(#"{"type":"findphone_state","on":true}"#.utf8))
        guard case .findphoneState(let on) = m else { return XCTFail() }
        XCTAssertTrue(on)
    }

    func testDecodeCal() {
        let json = """
        {"type":"cal","h":"abc123","from":5,"to":5000,"ev":[
          {"k":"k1","t":"Meeting","s":1000,"e":2000,"ad":false,"loc":"Room","n":"notes","cal":"Work","col":-16776961,"rm":[10,30]}
        ]}
        """
        let m = BLEMessage.decode(Data(json.utf8))
        guard case .cal(let cache) = m else { return XCTFail() }
        XCTAssertEqual(cache.h, "abc123")
        XCTAssertEqual(cache.events.count, 1)
        XCTAssertEqual(cache.events[0].k, "k1")
        XCTAssertEqual(cache.events[0].rm, [10, 30])
        XCTAssertEqual(cache.events[0].col, -16776961)
    }

    // MARK: BLEMessage encode (watch -> phone)

    private func jsonOf(_ m: BLEMessage) throws -> [String: Any] {
        let data = try m.encode()
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testEncodeFindphone() throws {
        let o = try jsonOf(.findphone(on: true))
        XCTAssertEqual(o["type"] as? String, "findphone")
        XCTAssertEqual(o["on"] as? Bool, true)
    }

    func testEncodeMedia() throws {
        let vol = try jsonOf(.media(cmd: "vol", v: 0.65))
        XCTAssertEqual(vol["type"] as? String, "media")
        XCTAssertEqual(vol["cmd"] as? String, "vol")
        XCTAssertEqual((vol["v"] as? NSNumber)?.doubleValue ?? -1, 0.65, accuracy: 0.001)
        let next = try jsonOf(.media(cmd: "next"))
        XCTAssertNil(next["v"])
    }

    func testEncodeHelloWithCal() throws {
        let o = try jsonOf(.hello(state: "active", cal: "abc"))
        XCTAssertEqual(o["cal"] as? String, "abc")
        let plain = try jsonOf(.hello(state: "active"))
        XCTAssertNil(plain["cal"])
    }

    // MARK: SharedStore round-trip

    func testSharedStoreRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("opi-test-\(UUID().uuidString)")
        let store = SharedStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }

        let status = PhoneStatus(bt: 66, bc: true, at: Date(timeIntervalSince1970: 1000))
        store.saveStatus(status)
        XCTAssertEqual(store.status(), status)

        let ev = CalEvent(k: "k", t: "T", s: 1, e: 2, ad: false, loc: "L", n: "N", cal: "C", col: -16776961, rm: [10])
        let cache = CalendarCache(h: "h1", from: 0, to: 10, events: [ev],
                                  updatedAt: Date(timeIntervalSince1970: 2000))
        store.saveCalendar(cache)
        XCTAssertEqual(store.calendar(), cache)

        let media = MediaSnapshot(on: true, app: "Spotify", t: "Song", ar: "Artist", pl: true, v: 0.5,
                                  at: Date(timeIntervalSince1970: 3000))
        store.saveMedia(media)
        XCTAssertEqual(store.media(), media)
    }

    // MARK: NotificationContent

    func testNotificationContentQuiet() throws {
        let payload = NotifPayload(i: "n1", p: "com.app", a: "App", t: "Title", b: "Body",
                                   w: 1000, x: nil, bt: nil, bc: nil)
        let quiet = NotificationContent.make(for: payload, quiet: true)
        XCTAssertNil(quiet.sound)
        XCTAssertEqual(quiet.userInfo["q"] as? Bool, true)
        let dict = try XCTUnwrap(quiet.userInfo["opi"] as? [String: Any])
        XCTAssertEqual(NotifPayload(jsonObject: dict), payload)

        let loud = NotificationContent.make(for: payload)
        XCTAssertNotNil(loud.sound)
        XCTAssertNil(loud.userInfo["q"])
    }

    // MARK: dismiss

    @MainActor
    func testDismissAll() {
        let model = AppModel.shared
        PendingQueue.shared.clear()
        func payload(_ id: String) -> NotifPayload {
            NotifPayload(i: id, p: "com.app", a: "App", t: "T", b: "B", w: 1, x: nil, bt: nil, bc: nil)
        }
        model.insert(payload("d1"))
        model.insert(payload("d2"))
        XCTAssertEqual(model.items.count, 2)
        model.dismissAll()
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertEqual(PendingQueue.shared.count, 2)
        PendingQueue.shared.clear()
    }
}
