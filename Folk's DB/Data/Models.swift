//
//  Models.swift
//  Folk's DB
//
//  A Collection is a namespace of unique keys. Each Entry maps one key to a typed value.
//  Schema changes must stay additive (new optional properties or new models) so stores from
//  earlier App Store versions keep opening with lightweight migration.
//  The schema must also stay CloudKit-compatible for iCloud sync: no unique attributes, a default
//  value for every non-optional attribute, and optional relationships (to-many ones too).
//  Uniqueness is enforced by FolkStore, and SyncMerger cleans up duplicates that sync brings in.
//
import Foundation
import SwiftData

@Model
class Collection {
    // Unique, enforced by FolkStore and SyncMerger (CloudKit allows no unique attributes). Kept in history tombstones for Spotlight.
    @Attribute(.preserveValueOnDeletion) var id: String = UUID().uuidString
    var name: String = "" // Unique ignoring case and accents, enforced by FolkStore; same-named collections from other devices merge in SyncMerger
    // Optional because CloudKit requires every relationship to be; read through `allEntries`
    @Relationship(deleteRule: .cascade, inverse: \Entry.collection) var entries: [Entry]? = []
    // Version 1.0 records; converted to entries on launch by LegacyMigrator
    @Relationship(deleteRule: .cascade, inverse: \KeyValueData.collection) var keyValueData: [KeyValueData]? = []

    /// Every stored entry, including expired ones that haven't been purged yet
    var allEntries: [Entry] { entries ?? [] }

    init(id: String = UUID().uuidString, name: String) {
        self.id = id
        self.name = name
    }
}

@Model
final class Entry {
    #Index<Entry>([\.key], [\.updatedAt], [\.expiresAt])

    // "<collection id>\u{1F}<key>": identifies a key within its collection, and serves as the Shortcuts entity ID.
    // Unique, enforced by FolkStore and SyncMerger. Kept in history tombstones so remote deletes leave Spotlight.
    @Attribute(.preserveValueOnDeletion) var lookupKey: String = ""
    var key: String = ""
    var kindRaw: String = "text"
    var json: String = "null"
    // Copies of the value for searching and sorting
    var textValue: String?
    var numberValue: Double?
    var createdAt: Date = Date.distantPast
    var updatedAt: Date = Date.distantPast
    var expiresAt: Date?
    var collection: Collection?

    /// Insert the entry into a context before setting `collection`.
    init(key: String, value: TypedValue, collectionID: String, now: Date, expiresAt: Date? = nil) {
        self.lookupKey = Entry.lookupKey(collectionID: collectionID, key: key)
        self.key = key
        self.kindRaw = value.kind.rawValue
        self.json = value.json.jsonText
        self.textValue = value.displayText
        self.numberValue = value.sortNumber
        self.createdAt = Entry.timestamp(now)
        self.updatedAt = Entry.timestamp(now)
        self.expiresAt = expiresAt
    }

    static func lookupKey(collectionID: String, key: String) -> String {
        "\(collectionID)\u{1F}\(key)"
    }

    var kind: ValueKind { ValueKind(rawValue: kindRaw) ?? .text }

    var value: TypedValue {
        get { TypedValue(kind: kind, json: (try? JSONValue.parse(json)) ?? .string(json)) }
        set {
            kindRaw = newValue.kind.rawValue
            json = newValue.json.jsonText
            textValue = newValue.displayText
            numberValue = newValue.sortNumber
        }
    }

    func isExpired(at date: Date) -> Bool {
        expiresAt.map { $0 <= date } ?? false
    }

    /// Whether `lhs` should be kept over `rhs` when both hold the same lookup key (rows synced in from
    /// two devices): the latest update, then the latest creation, then the larger value. Uses only data
    /// that is identical on every device, so each device picks the same row. False when they tie.
    static func isPreferred(_ lhs: Entry, over rhs: Entry) -> Bool {
        let (lhsUpdated, rhsUpdated) = (milliseconds(lhs.updatedAt), milliseconds(rhs.updatedAt))
        if lhsUpdated != rhsUpdated { return lhsUpdated > rhsUpdated }
        let (lhsCreated, rhsCreated) = (milliseconds(lhs.createdAt), milliseconds(rhs.createdAt))
        if lhsCreated != rhsCreated { return lhsCreated > rhsCreated }
        if lhs.json != rhs.json { return lhs.json > rhs.json }
        return lhs.kindRaw > rhs.kindRaw
    }

    /// Whole milliseconds since 1970, the precision CloudKit stores dates with.
    static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    /// A timestamp at the precision CloudKit stores, so the writing device and the others hold the same value.
    static func timestamp(_ date: Date) -> Date {
        Date(timeIntervalSince1970: Double(milliseconds(date)) / 1000)
    }
}

/// Points the ID of a collection that SyncMerger merged away to the collection that took its entries,
/// so Shortcuts actions that saved the old collection or entry ID keep working.
@Model
final class CollectionAlias {
    var oldID: String = ""
    var newID: String = ""
    var createdAt: Date = Date.distantPast

    init(oldID: String, newID: String, createdAt: Date) {
        self.oldID = oldID
        self.newID = newID
        self.createdAt = createdAt
    }
}
