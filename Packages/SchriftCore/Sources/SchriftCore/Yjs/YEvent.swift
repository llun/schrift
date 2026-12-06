import Foundation

// MARK: - Path

/// One step of a `YEvent` path — yjs's `Array<string|number>`: a map key for a
/// map child, the child's index among its **visible** siblings for a list child.
///
/// The literal conformances let a test spell a path exactly as the yjs oracle
/// records it (`[0, 0, 0]`, `["id"]`).
public enum YPathComponent: Equatable, Hashable, ExpressibleByIntegerLiteral, ExpressibleByStringLiteral {
    case index(UInt)
    case key(String)

    public init(integerLiteral value: UInt) { self = .index(value) }
    public init(stringLiteral value: String) { self = .key(value) }
}

// MARK: - Delta

/// One `insert` value in a text delta — yjs's `{ insert: string | object |
/// AbstractType }`.
public enum YDeltaInsert: Equatable {
    /// `ContentString` text — the only thing that lands here. A `ContentEmbed`
    /// whose value is a string is still an embed: it goes to `.embed(json:)`,
    /// because the store keeps the two content kinds apart and yjs's delta
    /// carries the embed's parsed value, not its text.
    case text(String)
    /// `ContentEmbed` — its raw JSON text. yjs carries the parsed value; the
    /// delta's insert is the same JSON value either way.
    case embed(json: String)
    /// `ContentType` — an embedded shared type (an `XmlElement` inside an
    /// `XmlText`). Compared by identity, as yjs's `===` would.
    case type(YType)

    public static func == (lhs: YDeltaInsert, rhs: YDeltaInsert) -> Bool {
        switch (lhs, rhs) {
        case (.text(let a), .text(let b)): return a == b
        case (.embed(let a), .embed(let b)): return a == b
        case (.type(let a), .type(let b)): return a === b
        default: return false
        }
    }
}

/// One attribute value in a delta op — the `ContentFormat` value's raw JSON text,
/// or JSON `null` (a `retain` that removes the attribute).
public enum YDeltaAttribute: Equatable, ExpressibleByStringLiteral {
    case json(String)
    case null

    public init(stringLiteral value: String) { self = .json(value) }

    /// The raw JSON text, or nil for JSON `null` — the shape `equalAttrs` takes.
    var jsonText: String? {
        switch self {
        case .json(let text): return text
        case .null: return nil
        }
    }
}

/// One operation of a text delta — yjs's `{ insert }` / `{ retain, attributes? }`
/// / `{ delete }`.
public struct YDeltaOp: Equatable {
    public enum Kind: Equatable {
        case insert(YDeltaInsert)
        case retain(UInt)
        case delete(UInt)
    }

    public var kind: Kind
    /// Absent (`nil`) when yjs omits the key — an insert with no attributes in
    /// force, a retain that changes none. Never `[:]`.
    public var attributes: [String: YDeltaAttribute]?

    static func insert(_ text: String, attributes: [String: YDeltaAttribute]? = nil) -> YDeltaOp {
        YDeltaOp(kind: .insert(.text(text)), attributes: attributes)
    }

    static func insert(_ value: YDeltaInsert, attributes: [String: YDeltaAttribute]? = nil) -> YDeltaOp {
        YDeltaOp(kind: .insert(value), attributes: attributes)
    }

    public static func retain(_ length: UInt, attributes: [String: YDeltaAttribute]? = nil) -> YDeltaOp {
        YDeltaOp(kind: .retain(length), attributes: attributes)
    }

    static func delete(_ length: UInt) -> YDeltaOp {
        YDeltaOp(kind: .delete(length), attributes: nil)
    }
}

// MARK: - Event

/// One change event — yjs `YEvent` (@4546), with `YTextEvent`'s delta folded in.
///
/// yjs splits the two classes because `YTextEvent` adds `childListChanged`,
/// `keysChanged` and `changes`; the only subclass state the change signal needs
/// is `delta`, which is nil for a non-text target, so one class covers both.
public final class YEvent {
    /// The type the event was raised on — yjs `YEvent.target`.
    public let target: YType
    /// The transaction that raised it — yjs `YEvent.transaction`.
    let transaction: YTransaction

    private var _path: [YPathComponent]?
    private var _delta: [YDeltaOp]?

    init(target: YType, transaction: YTransaction) {
        self.target = target
        self.transaction = transaction
    }

    /// yjs `getPathTo` (@4786) — the path from the root type to `target`: a map
    /// key for a map child, the child's index among its **visible** siblings for
    /// a list child.
    ///
    /// yjs's `YEvent.path` is relative to `currentTarget`, which only
    /// `observeDeep` changes; Schrift has no `observeDeep`, so the path is always
    /// from the root — the value yjs's `getPathTo(root, target)` produces.
    public var path: [YPathComponent] {
        if let cached = _path { return cached }
        var path: [YPathComponent] = []
        var child = target
        while let item = child.item {
            if let parentSub = item.parentSub {
                path.insert(.key(parentSub), at: 0)
            } else {
                var index: UInt = 0
                var sibling = item.parentType?.start
                while let current = sibling, current !== item {
                    if !current.deleted && current.countable { index += current.length }
                    sibling = current.right
                }
                path.insert(.index(index), at: 0)
            }
            guard let parent = item.parentType else { break }
            child = parent
        }
        _path = path
        return path
    }

    /// yjs `YTextEvent.delta` (@6893) — the Quill-style delta of this
    /// transaction's change to a text: `insert` (with the attributes in force),
    /// `retain` (with the attributes that changed) and `delete`.
    ///
    /// **Only valid during the `afterTransaction` call that raised this event.**
    /// It is computed from the transaction's before-state and delete set against
    /// the *live* item list, so once `cleanupTransactions` has gc'd and merged,
    /// the same read would describe a different store. yjs has the same rule, but
    /// no guard on this getter: `YTextEvent.delta` (@6893) silently recomputes
    /// against whatever the store holds now (and caches the first answer in
    /// `_delta`). The `errorComputeChanges` throw belongs to `YEvent.keys`
    /// (@4617), which checks `_transactionCleanups.length === 0` — a different
    /// property. Schrift documents the rule rather than throwing, because a delta
    /// is a read and a late read is a caller bug, not peer data.
    ///
    /// `nil` for a non-text target: plan §5 covers `XmlText` only, and an
    /// element's change is rebuilt from a projection of that block.
    ///
    /// yjs wraps the computation in `transact(...)`, which queues an empty extra
    /// transaction. Schrift does not: reading a delta must not open a transaction.
    /// The delta's *values* are unaffected — a redundant format contributes no op
    /// either way. What differs is the redundant format *item*: yjs's getter
    /// deletes it inside that queued transaction, and Schrift leaves it. For a
    /// remote transaction the B4 cleanup then removes *a* redundant item right after
    /// the hook, so the rendered attributes match yjs, though the surviving format
    /// item can be a different struct (see the concurrent-bold test: yjs's read
    /// deletes `2:0`, Schrift's cleanup deletes `1:11`). For a **local** transaction the cleanup is not
    /// armed (`!local` gates it), so a redundant format item would survive where
    /// yjs deletes it — today's write paths never mint one (`TextSpanDiff` emits a
    /// format only when the value changes, and `InlineContent` writes into fresh
    /// texts), so the divergence is unreachable, not merely unobserved.
    public var delta: [YDeltaOp]? {
        guard target.isText else { return nil }
        if let cached = _delta { return cached }
        let computed = computeDelta()
        _delta = computed
        return computed
    }

    /// yjs `YEvent.adds` (@4690) — whether this transaction minted the struct.
    func adds(_ `struct`: YStruct) -> Bool {
        `struct`.id.clock >= (transaction.beforeState[`struct`.id.client] ?? 0)
    }

    /// yjs `YEvent.deletes` (@4610) — whether this transaction deleted the
    /// struct (including one it added and then deleted).
    func deletes(_ `struct`: YStruct) -> Bool {
        transaction.deleteSet.isDeleted(`struct`.id)
    }

    // MARK: Delta computation

    private enum DeltaAction {
        case insert
        case retain
        case delete
    }

    /// yjs `YTextEvent.delta`'s body (@6893-7075), minus the `transact` wrapper.
    private func computeDelta() -> [YDeltaOp] {
        var delta: [YDeltaOp] = []
        // `currentAttributes` never holds JSON null (`updateCurrentAttributes`
        // deletes the key instead); `oldAttributes` treats absent as null, which
        // is how yjs reads it (`oldAttributes.get(key) ?? null`).
        var currentAttributes: [String: YTextAttributeValue] = [:]
        var oldAttributes: [String: YTextAttributeValue] = [:]
        var item = target.start
        var action: DeltaAction?
        var attributes: [String: YTextAttributeValue] = [:]
        var insertText: [UInt16] = []
        var insertValue: YDeltaInsert?
        var retain: UInt = 0
        var deleteLen: UInt = 0

        func insertAttributes() -> [String: YDeltaAttribute]? {
            guard !currentAttributes.isEmpty else { return nil }
            var result: [String: YDeltaAttribute] = [:]
            for (key, value) in currentAttributes { result[key] = .json(value.json) }
            return result
        }

        // Preserve the parsed value's identity through all three maps. Raw JSON
        // alone cannot distinguish shared nested containers from distinct ones.
        func equalAttrs(_ a: YTextAttributeValue?, _ b: YTextAttributeValue?) -> Bool {
            YJSONValue.equalAttrs(
                a?.json ?? "null", b?.json ?? "null", identityA: a?.identity, identityB: b?.identity)
        }

        func deltaAttributes() -> [String: YDeltaAttribute]? {
            guard !attributes.isEmpty else { return nil }
            return attributes.mapValues { $0.json == "null" ? .null : .json($0.json) }
        }

        func addOp() {
            guard let current = action else { return }
            switch current {
            case .delete:
                if deleteLen > 0 { delta.append(.delete(deleteLen)) }
                deleteLen = 0
            case .insert:
                if let value = insertValue {
                    // yjs's insert guard (@6932): `typeof insert === 'object' ||
                    // insert.length > 0`. A `ContentType` insert is an object, so
                    // it always qualifies; a `ContentEmbed` insert is the parsed
                    // value, so its JSON kind decides — see `insertProducesOp`.
                    if Self.insertProducesOp(value) {
                        delta.append(.insert(value, attributes: insertAttributes()))
                    }
                } else if !insertText.isEmpty {
                    // Decode once, at the op boundary: a surrogate pair split
                    // across two `ContentString` items is one character in JS.
                    delta.append(
                        .insert(
                            .text(String(decoding: insertText, as: UTF16.self)),
                            attributes: insertAttributes()))
                }
                insertText = []
                insertValue = nil
            case .retain:
                if retain > 0 {
                    delta.append(.retain(retain, attributes: deltaAttributes()))
                }
                retain = 0
            }
            action = nil
        }

        while let current = item {
            switch current.content {
            case .type, .embed:
                if adds(current) {
                    if !deletes(current) {
                        addOp()
                        action = .insert
                        if case .type(let type) = current.content {
                            insertValue = .type(type)
                        } else if case .embed(let json) = current.content {
                            insertValue = .embed(json: json)
                        }
                        addOp()
                    }
                } else if deletes(current) {
                    if action != .delete {
                        addOp()
                        action = .delete
                    }
                    deleteLen += 1
                } else if !current.deleted {
                    if action != .retain {
                        addOp()
                        action = .retain
                    }
                    retain += 1
                }

            case .string(let units):
                if adds(current) {
                    if !deletes(current) {
                        if action != .insert {
                            addOp()
                            action = .insert
                        }
                        insertText += units
                    }
                } else if deletes(current) {
                    if action != .delete {
                        addOp()
                        action = .delete
                    }
                    deleteLen += current.length
                } else if !current.deleted {
                    if action != .retain {
                        addOp()
                        action = .retain
                    }
                    retain += current.length
                }

            case .format(let key, let valueJSON):
                let value = YTextAttributeValue(json: valueJSON, identity: current.resolvedFormatIdentity())
                if adds(current) {
                    if !deletes(current) {
                        let curVal = currentAttributes[key]
                        if !equalAttrs(curVal, value) {
                            if action == .retain { addOp() }
                            if equalAttrs(value, oldAttributes[key]) {
                                attributes.removeValue(forKey: key)
                            } else {
                                attributes[key] = value
                            }
                        } else if valueJSON != "null" {
                            // yjs deletes the redundant item here, inside the
                            // transaction its delta getter opens. Schrift's delta
                            // is a pure read: a remote transaction's B4 cleanup
                            // removes it right after the hook, and a local one
                            // never mints it (see `delta`).
                        }
                    }
                } else if deletes(current) {
                    oldAttributes[key] = value
                    let curVal = currentAttributes[key]
                    if !equalAttrs(curVal, value) {
                        if action == .retain { addOp() }
                        attributes[key] = curVal ?? YTextAttributeValue(json: "null", identity: YAttributeIdentity())
                    }
                } else if !current.deleted {
                    oldAttributes[key] = value
                    if let attr = attributes[key] {
                        if !equalAttrs(attr, value) {
                            if action == .retain { addOp() }
                            if valueJSON != "null" {
                                attributes[key] = value
                            } else {
                                attributes.removeValue(forKey: key)
                            }
                        } else if attr.json != "null" {
                            // Redundant; see the `adds` branch above.
                        }
                    }
                }
                if !current.deleted {
                    if action == .insert { addOp() }
                    Self.updateCurrentAttributes(&currentAttributes, current)
                }

            case .deleted, .json, .binary, .any, .doc:
                // yjs's `switch` has no case for these, so they neither emit an
                // op nor break the current run.
                break
            }
            item = current.right
        }
        addOp()
        // yjs drops trailing retains that assign no attributes.
        while let last = delta.last, case .retain = last.kind, last.attributes == nil {
            delta.removeLast()
        }
        return delta
    }

    /// yjs's insert guard in `addOp` (@6932): `typeof insert === 'object' ||
    /// insert.length > 0`, applied to the two inserts `insertValue` can hold.
    ///
    /// A `ContentType` insert is a `YType` — an object, so always an op. A
    /// `ContentEmbed` insert is the *parsed* value, so the guard depends on its
    /// JSON kind: an object, an array and `null` are `typeof "object"`; a
    /// non-empty string has `length > 0`; `""`, a number and a boolean satisfy
    /// neither, and yjs emits **no op at all** for them — the embed is in the
    /// store but absent from the delta. An unparseable value (which yjs's
    /// `readJSON` would have refused at decode time) is treated the same way.
    private static func insertProducesOp(_ value: YDeltaInsert) -> Bool {
        switch value {
        case .type:
            return true
        case .embed(let json):
            switch YJSONValue.parse(json) {
            case .object, .array, .null: return true
            case .string(let text): return !text.isEmpty
            case .bool, .number, nil: return false
            }
        case .text(let text):
            // `insertValue` never holds text — `ContentString` accumulates in
            // `insertText` — but the guard is the same one yjs applies.
            return !text.isEmpty
        }
    }

    /// yjs `updateCurrentAttributes` (@6424): keep both raw JSON and value
    /// identity for `equalAttrs`; a null value deletes the key.
    private static func updateCurrentAttributes(_ current: inout [String: YTextAttributeValue], _ item: YItem) {
        guard case .format(let key, let valueJSON) = item.content else { return }
        if valueJSON == "null" {
            current.removeValue(forKey: key)
        } else {
            current[key] = YTextAttributeValue(json: valueJSON, identity: item.resolvedFormatIdentity())
        }
    }

    // MARK: Observer dispatch

    /// yjs `callTypeObservers` (@5030) — record `event` at `type` and at every
    /// ancestor up to the root, then call the type's own listeners (Schrift has
    /// none).
    ///
    /// The same event instance is shared by every ancestor, exactly as in yjs.
    static func callTypeObservers(_ type: YType, _ transaction: YTransaction, _ event: YEvent) {
        var current: YType? = type
        while let changed = current {
            transaction.addChangedParentType(changed, event)
            guard let item = changed.item, let parent = item.parentType else { break }
            current = parent
        }
    }
}

// MARK: - Type observer

extension YType {
    /// yjs `AbstractType._callObserver` (@5146) and its per-class overrides.
    ///
    /// yjs dispatches on the concrete class; Schrift has one `YType`, so the
    /// dispatch is `isText`. A text raises a `YTextEvent` (the one event with a
    /// delta) and arms B4's formatting cleanup; every other type raises a plain
    /// event. `YArray`/`YMap`/`YXmlElement`/`YXmlFragment` all do the same thing
    /// here — one event, no delta — because plan §5 covers `XmlText` deltas only.
    func callObserver(_ transaction: YTransaction, _ parentSubs: Set<String?>) {
        // yjs `AbstractType._callObserver` clears the search-marker cache on a
        // remote change. Schrift keeps no markers (see `_searchMarker`), so that
        // is a no-op.
        //
        // The event exists for `YDoc.afterTransaction` and its observers (the
        // undo manager's scope check) alone, so it is built only when one is
        // set: `changedParentTypes` is populated for them and nothing else reads
        // it, and building one event per changed type per ancestor is work a
        // replica with neither never consumes. yjs always
        // builds them because its `observe`/`observeDeep` listeners are the
        // consumers; Schrift has none.
        //
        // Every changed type gets an event, including a root. Schrift's roots are
        // bare (`YDoc.get`), and yjs's bare `AbstractType._callObserver` builds none;
        // but a yjs peer declares the root (BlockNote's `getXmlFragment`), and a
        // declared `YXmlFragment` (@7777) does. Schrift follows the declared shape.
        if transaction.doc.hasAfterTransactionObservers {
            let event = YEvent(target: self, transaction: transaction)
            YEvent.callTypeObservers(self, transaction, event)
        }
        // yjs `YText._callObserver` (@7158), shared by `YText` and `YXmlText`.
        //
        // yjs dispatches on the concrete class; Schrift has one `YType`, and a
        // root created by `applyUpdate` is a bare type whose kind the wire does
        // not carry (yjs's caller picks it with `getText`). So the arming keeps
        // the pre-existing reduction: any changed type with `_hasFormatting`
        // arms the cleanup. Only a text can hold a `ContentFormat`, so this is
        // the same set of types in practice.
        if !transaction.local, _hasFormatting {
            transaction.needFormattingCleanup = true
        }
    }
}
