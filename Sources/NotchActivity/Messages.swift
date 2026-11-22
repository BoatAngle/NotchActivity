import AppKit
import Contacts
import OSLog
import SQLite3
import SwiftUI
#if canImport(FoundationModels)
import FoundationModels
#endif

let messagesLog = Logger(subsystem: "com.harrisonbraun.notchactivity", category: "Messages")

// New text messages drop down from the notch.
//
// macOS gives other apps no way to see notifications, so this reads the Messages app's own
// database (~/Library/Messages/chat.db), which needs Full Disk Access. Names and photos come
// from Contacts. Summaries are written on this Mac by Apple Intelligence (Foundation Models).
// Nothing here goes over the network.

/// How much of a new message the island shows, from most to least.
enum MessageDetail: String, CaseIterable, Identifiable {
    case full, summary, beginning, sender, minimal

    var id: String { rawValue }

    var label: String {
        switch self {
        case .full: "Full message"
        case .summary: "Apple Intelligence summary"
        case .beginning: "Beginning of the message"
        case .sender: "Sender only"
        case .minimal: "Just “New Message”"
        }
    }

    var example: String {
        switch self {
        case .full: "Alex Rivera: “Are we still on for dinner at 7? I booked the Thai place…” (the whole text)"
        case .summary: "Alex Rivera: Confirming dinner at 7; may push to 7:30"
        case .beginning: "Alex Rivera: “Are we still on for dinner at 7?…”"
        case .sender: "Alex Rivera: Message"
        case .minimal: "New Message, with no name or text"
        }
    }
}

/// A message someone sent you, as read from the Messages database.
struct IncomingMessage {
    enum Kind { case text, photo, video, audio, attachment, reaction }

    var handle: String              // phone number or email address of the sender
    var chatID: String              // the conversation, so a burst of messages can be grouped
    var groupName: String?          // nil in a one-to-one chat; "" in an unnamed group
    var text: String                // attachment placeholder characters removed
    var kind: Kind
    var date: Date
    var contact: ContactCard?
    /// For the log: why no contact was found.
    var contactNote = ""

    var isGroup: Bool { groupName != nil }

    /// What the message is, without saying what it says.
    var kindLabel: String {
        switch kind {
        case .text: "Message"
        case .photo: "Photo"
        case .video: "Video"
        case .audio: "Audio message"
        case .attachment: "Attachment"
        case .reaction: "Reacted to a message"
        }
    }

    /// The message itself, or what it is when it has no words.
    var body: String { text.isEmpty ? kindLabel : text }
}

struct ContactCard {
    var name: String
    var photo: Data?
    var initials: String
}

/// One message notification on the island. Consecutive messages in the same conversation
/// fold into one banner with a count.
struct MessageBanner: Equatable, Identifiable {
    let id = UUID()
    var chatID: String
    var sender: String              // as shown at the chosen detail level
    var realSender: String          // shown when the message is revealed on hover
    var group: String?
    var photo: NSImage?
    var initials: String?
    var showsAppIcon = false        // "New Message" level: the Messages icon instead of a face
    var preview: String?            // the line under the name at the chosen level
    var full: String                // everything received in this burst, newest last
    var texts: [String]             // the same, one entry per message (for summaries)
    var detail: MessageDetail = .beginning
    var isSummary = false
    var summarizing = false
    var count = 1
    var openURL: URL?

    /// First words of a message, cut at a word boundary.
    static func beginning(_ text: String, limit: Int = 42) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        guard flat.count > limit else { return flat }
        let cut = flat.prefix(limit)
        let end = cut.lastIndex(of: " ").flatMap { cut.distance(from: cut.startIndex, to: $0) > limit / 2 ? $0 : nil }
        return String(end.map { cut[..<$0] } ?? cut).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }
}

// MARK: - Watching for new messages

@MainActor @Observable
final class MessageMonitor {
    enum Access: Equatable {
        case off
        case checking
        case granted
        case needsFullDiskAccess
        case unavailable(String)
    }

    private(set) var access: Access = .off
    private(set) var contactsDenied = false
    @ObservationIgnored var onMessage: ((IncomingMessage) -> Void)?

    @ObservationIgnored private let queue = DispatchQueue(label: "notchactivity.messages", qos: .utility)
    @ObservationIgnored private let store = MessageStore()
    @ObservationIgnored private let contacts = ContactBook()
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var polling = false

    func setEnabled(_ on: Bool) {
        timer?.invalidate()
        timer = nil
        guard on else {
            access = .off
            queue.async { [store] in store.close() }
            return
        }
        access = .checking
        requestContacts()
        queue.async { [contacts] in contacts.prepare() }
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        t.tolerance = 0.25
        RunLoop.main.add(t, forMode: .common)
        timer = t
        poll()
    }

    private func requestContacts() {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        messagesLog.notice("Contacts access: \(String(describing: status.rawValue), privacy: .public) (0 not asked, 1 restricted, 2 denied, 3 allowed)")
        switch status {
        case .notDetermined:
            CNContactStore().requestAccess(for: .contacts) { granted, _ in
                messagesLog.notice("Contacts access \(granted ? "allowed" : "not allowed", privacy: .public)")
                DispatchQueue.main.async { MainActor.assumeIsolated { self.contactsDenied = !granted } }
            }
        case .denied, .restricted:
            contactsDenied = true
        default:
            contactsDenied = false
        }
    }

    private func poll() {
        guard !polling else { return }
        polling = true
        let store = self.store, contacts = self.contacts
        queue.async {
            var result = Access.granted
            var found: [IncomingMessage] = []
            if !store.isOpen {
                switch store.open() {
                case .ok: messagesLog.notice("Reading new messages from the Messages database")
                case .noAccess: result = .needsFullDiskAccess
                case .unreadable(let why): result = .unavailable(why)
                }
            }
            if result == .granted {
                found = store.fetchNew().map { message in
                    var m = message
                    m.contact = contacts.card(for: m.handle)
                    if m.contact == nil { m.contactNote = contacts.lastMiss }
                    return m
                }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.polling = false
                    guard self.timer != nil else { return }
                    if self.access != result {
                        if result == .needsFullDiskAccess { messagesLog.notice("Messages needs Full Disk Access") }
                        self.access = result
                    }
                    for m in found { self.onMessage?(m) }
                }
            }
        }
    }
}

// MARK: - The Messages database

/// Reads `~/Library/Messages/chat.db` read-only. Used only on `MessageMonitor`'s queue.
/// The schema is private: the columns this needs are checked when it opens.
final class MessageStore: @unchecked Sendable {
    enum OpenResult { case ok, noAccess, unreadable(String) }

    private var db: OpaquePointer?
    private var statement: OpaquePointer?
    private var lastRowID: Int64 = 0

    static var path: String { NSHomeDirectory() + "/Library/Messages/chat.db" }

    var isOpen: Bool { db != nil }

    func open() -> OpenResult {
        close()
        // Full Disk Access is what decides whether this file can be opened.
        let fd = Darwin.open(Self.path, O_RDONLY)
        if fd < 0 {
            let err = errno
            if err == EPERM || err == EACCES { return .noAccess }
            if err == ENOENT { return .unreadable("Messages hasn't been set up on this Mac.") }
            return .unreadable(String(cString: strerror(err)))
        }
        Darwin.close(fd)

        var handle: OpaquePointer?
        guard sqlite3_open_v2(Self.path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let handle else {
            sqlite3_close(handle)
            return .unreadable("The Messages database couldn't be opened.")
        }
        sqlite3_busy_timeout(handle, 250)
        db = handle

        let needed: [String: [String]] = [
            "message": ["text", "attributedBody", "date", "is_from_me", "handle_id",
                        "associated_message_type", "item_type", "cache_has_attachments"],
            "handle": ["id"],
            "chat": ["guid", "display_name", "style"],
            "chat_message_join": ["chat_id", "message_id"],
        ]
        for (table, columns) in needed {
            let have = Set(self.columns(of: table))
            let missing = columns.filter { !have.contains($0) }
            if !missing.isEmpty {
                messagesLog.error("Messages database: \(table, privacy: .public) lacks \(missing.joined(separator: ", "), privacy: .public)")
                close()
                return .unreadable("This version of Messages stores texts differently; NotchActivity can't read them yet.")
            }
        }
        let attachments = Set(columns(of: "attachment")).contains("mime_type")
            && Set(columns(of: "message_attachment_join")).contains("attachment_id")

        let mime = attachments
            ? "(SELECT a.mime_type FROM message_attachment_join j JOIN attachment a ON a.ROWID = j.attachment_id WHERE j.message_id = m.ROWID LIMIT 1)"
            : "NULL"
        let sql = """
            SELECT m.ROWID, m.text, m.attributedBody, m.date, m.is_from_me, m.associated_message_type,
                   m.item_type, m.cache_has_attachments, IFNULL(h.id, ''),
                   IFNULL(c.guid, ''), c.display_name, IFNULL(c.style, 0), \(mime)
            FROM message m
            LEFT JOIN handle h ON h.ROWID = m.handle_id
            LEFT JOIN chat_message_join cj ON cj.message_id = m.ROWID
            LEFT JOIN chat c ON c.ROWID = cj.chat_id
            WHERE m.ROWID > ?1
            ORDER BY m.ROWID
            LIMIT 100
            """
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
            messagesLog.error("Messages database: query failed to prepare: \(String(cString: sqlite3_errmsg(handle)), privacy: .public)")
            close()
            return .unreadable("The Messages database couldn't be read.")
        }
        // Start from now: only messages that arrive from here on are shown.
        lastRowID = scalar("SELECT IFNULL(MAX(ROWID), 0) FROM message")
        return .ok
    }

    func close() {
        sqlite3_finalize(statement)
        statement = nil
        sqlite3_close(db)
        db = nil
    }

    /// Messages from other people added since the last call. Sync backlogs (messages more than
    /// five minutes old, e.g. after the Mac wakes) are skipped rather than replayed.
    func fetchNew() -> [IncomingMessage] {
        guard let statement else { return [] }
        sqlite3_reset(statement)
        sqlite3_bind_int64(statement, 1, lastRowID)
        var seen = Set<Int64>()
        var result: [IncomingMessage] = []
        let oldest = Date().addingTimeInterval(-300)

        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_BUSY || step == SQLITE_LOCKED { break }    // try again next poll
            guard step == SQLITE_ROW else { break }
            let row = sqlite3_column_int64(statement, 0)
            lastRowID = max(lastRowID, row)
            guard seen.insert(row).inserted else { continue }            // a message in two chats

            let fromMe = sqlite3_column_int(statement, 4) != 0
            let associated = Int(sqlite3_column_int(statement, 5))
            let itemType = sqlite3_column_int(statement, 6)
            // item_type other than 0 is a group event (renamed, someone added); 3000+ undoes a reaction.
            guard !fromMe, itemType == 0, associated == 0 || (2000..<3000).contains(associated) else {
                messagesLog.notice("Skipped a new row: \(fromMe ? "sent by you" : itemType != 0 ? "a group event (item type \(itemType))" : "a removed reaction", privacy: .public)")
                continue
            }

            var text = Self.string(statement, 1) ?? Self.blob(statement, 2).flatMap(Self.text(fromAttributedBody:)) ?? ""
            text = text.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)

            let kind: IncomingMessage.Kind
            if (2000..<3000).contains(associated) {
                kind = .reaction
            } else if !text.isEmpty {
                kind = .text
            } else if sqlite3_column_int(statement, 7) != 0 {
                let mime = Self.string(statement, 12) ?? ""
                kind = mime.hasPrefix("image/") ? .photo : mime.hasPrefix("video/") ? .video
                    : mime.hasPrefix("audio/") ? .audio : .attachment
            } else {
                messagesLog.notice("Skipped a new message with no text or attachment")
                continue
            }

            // Nanoseconds since 2001 (seconds in old databases).
            let raw = sqlite3_column_int64(statement, 3)
            let date = Date(timeIntervalSinceReferenceDate: raw > 10_000_000_000 ? Double(raw) / 1e9 : Double(raw))
            guard date >= oldest else {
                messagesLog.notice("Skipped a message dated \(Int(-date.timeIntervalSinceNow), privacy: .public) s ago (sync backlog)")
                continue
            }

            let handle = Self.string(statement, 8) ?? ""
            let chat = Self.string(statement, 9) ?? ""
            let style = sqlite3_column_int(statement, 11)
            result.append(IncomingMessage(handle: handle, chatID: chat.isEmpty ? handle : chat,
                                          groupName: style == 43 ? (Self.string(statement, 10) ?? "") : nil,
                                          text: text, kind: kind, date: date))
        }
        return result
    }

    // MARK: Reading text

    /// Newer versions of Messages leave `text` empty and keep the words in `attributedBody`, an
    /// NSAttributedString in the old "typedstream" archive format. The string follows the
    /// "NSString" class name: a `+` marker, a length, then UTF-8 bytes. Lengths under 128 are one
    /// byte; 0x81 means a 2-byte and 0x82 a 4-byte little-endian length follows.
    static func text(fromAttributedBody blob: Data) -> String? {
        let bytes = [UInt8](blob)
        guard let found = bytes.firstRange(of: Array("NSString".utf8)) else { return nil }
        var i = found.upperBound
        let limit = min(bytes.count, i + 12)
        while i < limit, bytes[i] != 0x2B { i += 1 }
        i += 1
        guard i < bytes.count else { return nil }
        var length = 0
        switch bytes[i] {
        case 0x81:
            guard i + 2 < bytes.count else { return nil }
            length = Int(bytes[i + 1]) | Int(bytes[i + 2]) << 8
            i += 3
        case 0x82:
            guard i + 4 < bytes.count else { return nil }
            length = Int(bytes[i + 1]) | Int(bytes[i + 2]) << 8 | Int(bytes[i + 3]) << 16 | Int(bytes[i + 4]) << 24
            i += 5
        case let b where b < 0x80:
            length = Int(b)
            i += 1
        default:
            return nil
        }
        guard length > 0, i + length <= bytes.count else { return nil }
        return String(decoding: bytes[i..<(i + length)], as: UTF8.self)
    }

    // MARK: SQLite helpers

    private func columns(of table: String) -> [String] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table))", -1, &stmt, nil) == SQLITE_OK else { return [] }
        var names: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let name = Self.string(stmt, 1) { names.append(name) }
        }
        return names
    }

    private func scalar(_ sql: String) -> Int64 {
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int64(stmt, 0)
    }

    private static func string(_ stmt: OpaquePointer?, _ column: Int32) -> String? {
        guard let p = sqlite3_column_text(stmt, column) else { return nil }
        return String(cString: p)
    }

    private static func blob(_ stmt: OpaquePointer?, _ column: Int32) -> Data? {
        guard let p = sqlite3_column_blob(stmt, column) else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, column))
        return count > 0 ? Data(bytes: p, count: count) : nil
    }
}

// MARK: - Contacts

/// Names and photos for phone numbers and email addresses. Used only on `MessageMonitor`'s queue.
///
/// Numbers are matched on their digits alone (the last ten), the way Messages does, because a
/// contact card might say "(555) 010-2030" while the message comes from "+15550102030". The
/// index is built once and rebuilt when Contacts changes.
final class ContactBook: @unchecked Sendable {
    private let store = CNContactStore()
    private var index: [String: CNContact]?
    private var observer: NSObjectProtocol?
    /// Why the last lookup found no one, for the log (never the address itself).
    private(set) var lastMiss = ""

    private static let keys: [CNKeyDescriptor] = [
        CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
        CNContactGivenNameKey as CNKeyDescriptor, CNContactFamilyNameKey as CNKeyDescriptor,
        CNContactOrganizationNameKey as CNKeyDescriptor, CNContactThumbnailImageDataKey as CNKeyDescriptor,
        CNContactPhoneNumbersKey as CNKeyDescriptor, CNContactEmailAddressesKey as CNKeyDescriptor,
    ]

    init() {
        observer = NotificationCenter.default.addObserver(forName: .CNContactStoreDidChange, object: nil, queue: nil) { [weak self] _ in
            self?.index = nil
        }
    }

    func card(for handle: String) -> ContactCard? {
        let digits = handle.filter(\.isNumber)
        let shape = handle.isEmpty ? "no sender address" : handle.contains("@") ? "an email address"
            : "a number with \(digits.count) digits"
        guard !handle.isEmpty else { lastMiss = shape; return nil }
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else {
            lastMiss = "no Contacts access"
            return nil
        }
        if index == nil { buildIndex() }
        guard let contact = index?[Self.key(handle)] else {
            lastMiss = "\(shape), no matching card among \(index?.count ?? 0) numbers and addresses"
            return nil
        }
        let full = CNContactFormatter.string(from: contact, style: .fullName) ?? ""
        let name = full.isEmpty ? (contact.organizationName.isEmpty ? handle : contact.organizationName) : full
        let initials = [contact.givenName, contact.familyName].compactMap { $0.first.map(String.init) }.joined()
        return ContactCard(name: name, photo: contact.thumbnailImageData,
                           initials: initials.isEmpty ? String(name.prefix(1)) : initials)
    }

    /// Builds the index ahead of the first message, when Contacts access is already there.
    func prepare() {
        if index == nil, CNContactStore.authorizationStatus(for: .contacts) == .authorized { buildIndex() }
    }

    /// Lowercased for email addresses; the last ten digits for phone numbers.
    static func key(_ address: String) -> String {
        if address.contains("@") { return address.lowercased().trimmingCharacters(in: .whitespaces) }
        return String(address.filter(\.isNumber).suffix(10))
    }

    private func buildIndex() {
        var built: [String: CNContact] = [:]
        let request = CNContactFetchRequest(keysToFetch: Self.keys)
        do {
            try store.enumerateContacts(with: request) { contact, _ in
                for number in contact.phoneNumbers {
                    let key = Self.key(number.value.stringValue)
                    if key.count >= 7, built[key] == nil { built[key] = contact }
                }
                for email in contact.emailAddresses {
                    let key = Self.key(email.value as String)
                    if !key.isEmpty, built[key] == nil { built[key] = contact }
                }
            }
            messagesLog.notice("Contacts index: \(built.count, privacy: .public) numbers and addresses")
        } catch {
            messagesLog.error("Contacts couldn't be read: \((error as NSError).domain, privacy: .public) \((error as NSError).code, privacy: .public)")
        }
        index = built
    }
}

// MARK: - Apple Intelligence summaries

enum MessageSummarizer {
    /// Apple Intelligence is on, and this Mac supports it.
    static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), case .available = SystemLanguageModel.default.availability { return true }
        #endif
        return false
    }

    /// A one-line summary written on this Mac, or nil if the model isn't available or declines.
    static func summarize(_ texts: [String]) async -> String? {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *), isAvailable else { return nil }
        let session = LanguageModelSession(instructions: """
            You write the one-line summary a notification shows for new text messages. \
            Use at most 12 words, in the language of the messages. Keep names, times, places \
            and amounts exactly as written. Say only what the messages say. No quotation marks.
            """)
        let messages = texts.suffix(6).map { "- \($0)" }.joined(separator: "\n")
        do {
            let reply = try await session.respond(to: "Messages:\n\(messages)", options: GenerationOptions(temperature: 0.2))
            let line = reply.content
                .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"“”")))
                .split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            return line.isEmpty ? nil : line
        } catch {
            messagesLog.notice("Summary unavailable: \(String(describing: type(of: error)), privacy: .public)")
            return nil
        }
        #else
        return nil
        #endif
    }
}

enum MessageIcons {
    static let app: NSImage = NSWorkspace.shared.icon(forFile: "/System/Applications/Messages.app")
    static let summarySymbol: String =
        NSImage(systemSymbolName: "apple.intelligence", accessibilityDescription: nil) != nil ? "apple.intelligence" : "sparkles"
}

// MARK: - Showing messages on the island

extension NotchController {
    /// A new message from the database (or a sample, when `detail` is given for a preview).
    func messageArrived(_ m: IncomingMessage, preview detail: MessageDetail? = nil) {
        let s = model.settings
        if detail == nil {
            let skip: String? =
                !s[.messages] ? "message notifications are off"
                : m.isGroup && !s[.messageGroups] ? "group conversations are turned off"
                : m.contact == nil && !s[.messageUnknown] ? "the sender isn't in Contacts"
                : m.kind == .reaction && !s[.messageReactions] ? "reactions are turned off"
                : !s[.messageWhileActive] && NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.MobileSMS"
                    ? "Messages is the active app" : nil
            if let skip {
                messagesLog.notice("Message not shown: \(skip, privacy: .public)")
                return
            }
            messagesLog.notice("New \(m.isGroup ? "group message" : "message", privacy: .public) (\(String(describing: m.kind), privacy: .public)) from \(m.contact == nil ? "someone not in Contacts (\(m.contactNote))" : "a contact", privacy: .public)")
        }
        guard model.hasNotch, !model.hiddenByUser, !model.obscured, !model.searching, !model.welcoming,
              !model.dropTargeting else {
            if detail == nil { messagesLog.notice("Message not shown: the island is hidden or busy") }
            return
        }

        // Another message in the conversation that's on screen folds into it.
        if var current = model.message, current.chatID == m.chatID {
            current.count += 1
            current.texts.append(m.body)
            current.full = current.texts.joined(separator: "\n")
            apply(detail ?? s.messageDetail, to: &current, latest: m)
            withAnimation(Island.morph) { model.message = current }
            haptic()
            summarizeIfNeeded(current)
            scheduleMessageDismissal()
            return
        }
        if model.message != nil {
            messageQueue.append(m)
            return
        }
        show([m], detail: detail ?? s.messageDetail)
    }

    func dismissMessage() {
        messageWork?.cancel()
        messageWork = nil
        guard model.message != nil else { return }
        withAnimation(Island.settle) {
            model.message = nil
            model.revealMessage = false
        }
        guard !messageQueue.isEmpty else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            MainActor.assumeIsolated { self?.showNextMessage() }
        }
    }

    /// Click on a message: open the conversation in Messages.
    func openMessage() {
        if let url = model.message?.openURL { NSWorkspace.shared.open(url) }
        dismissMessage()
    }

    /// A sample message, to try the detail levels. `reveal` shows it as if the pointer rested on it.
    func previewMessage(detail: MessageDetail? = nil, reveal: Bool = false) {
        dismissMessage()
        messageQueue.removeAll()
        let sample = IncomingMessage(
            handle: "", chatID: "preview", groupName: nil,
            text: "Are we still on for dinner at 7? I booked the Thai place downtown, but traffic is awful, so we could push it to 7:30 if that works better for you.",
            kind: .text, date: Date(),
            contact: ContactCard(name: "Alex Rivera", photo: nil, initials: "AR"))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.messageArrived(sample, preview: detail ?? self.model.settings.messageDetail)
                if reveal { withAnimation(Island.morph) { self.model.revealMessage = true } }
            }
        }
    }

    private func showNextMessage() {
        guard model.message == nil, let first = messageQueue.first else { return }
        let batch = messageQueue.filter { $0.chatID == first.chatID }
        messageQueue.removeAll { $0.chatID == first.chatID }
        guard model.hasNotch, !model.hiddenByUser, !model.obscured else { messageQueue.removeAll(); return }
        show(batch, detail: model.settings.messageDetail)
    }

    private func show(_ messages: [IncomingMessage], detail: MessageDetail) {
        guard let latest = messages.last else { return }
        let name = latest.contact?.name ?? (latest.handle.isEmpty ? "Unknown" : latest.handle)
        let photo = model.settings[.messagePhotos] ? latest.contact?.photo.flatMap(NSImage.init(data:)) : nil
        var banner = MessageBanner(chatID: latest.chatID, sender: name, realSender: name, group: latest.groupName,
                                   photo: photo, initials: latest.contact?.initials,
                                   full: messages.map(\.body).joined(separator: "\n"),
                                   texts: messages.map(\.body), count: messages.count,
                                   openURL: Self.conversationURL(latest))
        apply(detail, to: &banner, latest: latest)
        withAnimation(Island.morph) { model.message = banner }
        haptic()
        summarizeIfNeeded(banner)
        scheduleMessageDismissal()
    }

    /// Fills in what the banner says at a detail level.
    private func apply(_ detail: MessageDetail, to b: inout MessageBanner, latest m: IncomingMessage) {
        b.detail = detail
        b.sender = b.realSender
        b.showsAppIcon = false
        b.isSummary = false
        b.summarizing = false
        let newest = b.texts.last ?? m.body
        switch detail {
        case .full:
            b.preview = newest
        case .summary:
            // One short message says it better than a summary would.
            if b.texts.count == 1, newest.count <= 60 || m.kind != .text {
                b.preview = newest
            } else if MessageSummarizer.isAvailable {
                b.summarizing = true
                b.preview = nil
            } else {
                b.preview = MessageBanner.beginning(newest)
            }
        case .beginning:
            b.preview = MessageBanner.beginning(newest)
        case .sender:
            b.preview = b.count > 1 ? "\(b.count) messages" : m.kindLabel
        case .minimal:
            b.sender = b.count > 1 ? "\(b.count) New Messages" : "New Message"
            b.showsAppIcon = true
            b.preview = nil
        }
    }

    private func summarizeIfNeeded(_ banner: MessageBanner) {
        guard banner.summarizing else { return }
        let id = banner.id, texts = banner.texts
        Task { @MainActor [weak self] in
            let summary = await MessageSummarizer.summarize(texts)
            guard let self, var current = self.model.message, current.id == id, current.texts == texts else { return }
            current.summarizing = false
            if let summary {
                current.preview = summary
                current.isSummary = true
            } else {
                current.preview = MessageBanner.beginning(texts.last ?? "")
            }
            withAnimation(Island.morph) { self.model.message = current }
            self.scheduleMessageDismissal()
        }
    }

    /// Counts down from the last change; waits while the pointer rests on the message.
    private func scheduleMessageDismissal() {
        messageWork?.cancel()
        guard let id = model.message?.id else { return }
        let seconds = model.settings.messageSeconds + (model.message?.summarizing == true ? 4 : 0)
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.messageTimeUp(id) }
        }
        messageWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func messageTimeUp(_ id: UUID) {
        guard model.message?.id == id else { return }
        if model.hovering || model.revealMessage {
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.messageTimeUp(id) }
            }
            messageWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + (model.revealMessage ? 4 : 1), execute: work)
            if model.revealMessage, !model.hovering { model.revealMessage = false }
            return
        }
        dismissMessage()
    }

    /// The conversation in Messages: `sms:` / `imessage:` for one person, the app for a group.
    static func conversationURL(_ m: IncomingMessage) -> URL? {
        guard !m.isGroup, !m.handle.isEmpty else { return URL(fileURLWithPath: "/System/Applications/Messages.app") }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "+@._-")
        guard let handle = m.handle.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: "\(m.handle.contains("@") ? "imessage" : "sms"):\(handle)")
    }
}
