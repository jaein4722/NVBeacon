import Foundation
import NVBeaconCore
import Testing
@testable import NVBeaconWindowsKit

@Test func watchFileKeepsWatchesWhenAHistoryKindIsUnknown() throws {
    let json = #"""
    {"processWatches": [], "idleWatches": [],
     "history": [{"id": "6F9619FF-8B86-D011-B42D-00C04FC964FF", "timestamp": "2026-01-01T00:00:00Z", "kind": "fromTheFuture"},
                 {"id": "7F9619FF-8B86-D011-B42D-00C04FC964FF", "timestamp": "2026-01-01T00:00:00Z", "kind": "serverDisconnected"}]}
    """#
    let saved = try JSONDecoder.iso.decode(WatchStore.Saved.self, from: Data(json.utf8))
    #expect(saved.history.map(\.kind) == [.serverDisconnected])
}
