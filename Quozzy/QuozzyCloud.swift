//
//  QuozzyCloud.swift
//  Quozzy
//
//  Each player's finished round (score, words, comment) in CloudKit's public database: one
//  "MatchResult" record per match and player, named from both ids, holding the player's slot as
//  JSON text. GameKit still owns matchmaking, turns and ending the match; this only makes sure
//  the opponent's result can be read, whenever the app next asks.
//
//  Nothing here calls Lua. A Lua callback delivered while the render thread is inside an objc
//  property read runs re-entrantly on a corrupted stack and crashed LuaKit on device (STRUCTURE.md,
//  "CloudKit result store"). So Lua calls these as plain methods and collects the answers with
//  `objc.QZCloud.poll` (JSON text, once every few frames) -- the pattern TerminalGang's TGCloud uses.
//
//  Events:
//    {t = "saved", match, player, payload}     my result (exactly this payload) is in CloudKit
//    {t = "result", match, player, payload}    a player's result, fetched
//    {t = "missing", match, player}            no record yet
//    {t = "deleted", match, player}            my record is gone (or never existed)
//    {t = "error", op, match, player, text, signIn}
//

import Foundation
import CloudKit

@objc(QZCloud) final class QZCloud: NSObject {

    static let containerID = "iCloud.com.jessewonderclark.letterquake"
    static let recordType = "MatchResult"
    static var db: CKDatabase { CKContainer(identifier: containerID).publicCloudDatabase }

    private static var events: [[String: Any]] = []
    private static let lock = NSLock()

    static func post(_ e: [String: Any]) {
        lock.lock(); events.append(e); lock.unlock()
    }

    /// Zero-argument methods are read by the bridge as properties and must return a value.
    @objc static func poll() -> String {
        lock.lock()
        let out = events
        events.removeAll()
        lock.unlock()
        guard !out.isEmpty, let data = try? JSONSerialization.data(withJSONObject: out),
              let text = String(data: data, encoding: .utf8) else { return "[]" }
        return text
    }

    @objc static func available() -> String { "yes" }

    /// letters, digits and dashes only (a record name may not start with an underscore)
    private static func recordID(_ match: String, _ player: String) -> CKRecord.ID {
        let safe = { (t: String) in String(t.map { $0.isLetter || $0.isNumber ? $0 : "-" }) }
        return CKRecord.ID(recordName: "R-\(safe(match))-\(safe(player))")
    }

    /// Writes my record, replacing whatever it held: the score goes out when the round ends and the
    /// same record is rewritten once the comment is decided. Only the player's own device writes it
    /// (the name holds the player id; the public database lets only the creator change a record).
    @objc static func resultSend(_ match: String, player: String, payload: String) {
        let record = CKRecord(recordType: recordType, recordID: recordID(match, player))
        record["matchID"] = match as NSString
        record["playerID"] = player as NSString
        record["payload"] = payload as NSString
        record["updatedAt"] = NSNumber(value: Int(Date().timeIntervalSince1970))
        Task {
            do {
                let (saved, _) = try await db.modifyRecords(saving: [record], deleting: [],
                                                            savePolicy: .allKeys, atomically: false)
                if let result = saved[record.recordID] { _ = try result.get() }
                post(["t": "saved", "match": match, "player": player, "payload": payload])
            } catch {
                NSLog("🧑‍💻 [swift] QZCloud send %@: %@", match, String(describing: error))
                post(["t": "error", "op": "send", "match": match, "player": player,
                      "text": error.localizedDescription,
                      "signIn": (error as? CKError)?.code == .notAuthenticated])
            }
        }
    }

    /// Removes my record once it has served its purpose (ResultStore.cleanup, 30 days on).
    @objc static func resultDelete(_ match: String, player: String) {
        Task {
            do {
                _ = try await db.deleteRecord(withID: recordID(match, player))
                post(["t": "deleted", "match": match, "player": player])
            } catch let error as CKError where error.code == .unknownItem {
                post(["t": "deleted", "match": match, "player": player])
            } catch {
                NSLog("🧑‍💻 [swift] QZCloud delete %@: %@", match, String(describing: error))
                post(["t": "error", "op": "delete", "match": match, "player": player,
                      "text": error.localizedDescription,
                      "signIn": (error as? CKError)?.code == .notAuthenticated])
            }
        }
    }

    @objc static func resultFetch(_ match: String, player: String) {
        Task {
            do {
                let record = try await db.record(for: recordID(match, player))
                if let payload = record["payload"] as? String {
                    post(["t": "result", "match": match, "player": player, "payload": payload])
                } else {
                    post(["t": "missing", "match": match, "player": player])
                }
            } catch let error as CKError where error.code == .unknownItem {
                post(["t": "missing", "match": match, "player": player])
            } catch {
                NSLog("🧑‍💻 [swift] QZCloud fetch %@: %@", match, String(describing: error))
                post(["t": "error", "op": "fetch", "match": match, "player": player,
                      "text": error.localizedDescription,
                      "signIn": (error as? CKError)?.code == .notAuthenticated])
            }
        }
    }
}
