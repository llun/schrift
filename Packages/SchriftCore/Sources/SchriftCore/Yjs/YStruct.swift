import Foundation

// MARK: - Base struct

/// A struct in the live store — yjs `AbstractStruct` (@8459).
///
/// A class hierarchy rather than an enum because the algorithm wires structs to
/// one another **by identity** (`this.left.right = this`, `Set<Item>` membership,
/// `o !== this.right`), which only reference types provide.
///
/// The defaults here are yjs's own: `mergeWith` returns false on `AbstractStruct`,
/// while `deleted`/`getMissing`/`delete` are defined identically on `GC` and
/// `Skip` (deleted, no dependencies, deleting is a no-op). `YItem` overrides all
/// four. `YStruct` itself is never instantiated.
public class YStruct {
    public var id: YID
    public var length: UInt

    init(id: YID, length: UInt) {
        self.id = id
        self.length = length
    }

    /// yjs: `GC`/`Skip` both `return true`; `Item` reads its info bit.
    public var deleted: Bool { true }

    /// yjs `AbstractStruct.mergeWith` (@8487) — "does *not* remove right from
    /// StructStore"; the caller does that.
    func mergeWith(_ right: YStruct) -> Bool { false }

    /// yjs: the client id of a struct this one causally depends on and that has
    /// not arrived, or nil. `GC`/`Skip` never depend on anything.
    func getMissing(_ transaction: YTransaction, _ store: YStructStore) throws -> UInt? { nil }

    /// yjs: `GC.delete`/`Skip.delete` are no-ops.
    func delete(_ transaction: YTransaction) {}

    func integrate(_ transaction: YTransaction, offset: Int) throws {
        throw YIntegrationError.methodUnimplemented
    }
}

// MARK: - GC

/// A garbage-collected span — yjs `GC` (@8510). Content ref 0.
///
/// GCs exist in this milestone even though `YDoc.gc` is off: they arrive on the
/// wire from peers that *do* collect, and `YItem.integrate` mints one whenever an
/// item turns out to have no parent.
final class YGC: YStruct {
    override func mergeWith(_ right: YStruct) -> Bool {
        guard type(of: right) == YGC.self else { return false }
        length += right.length
        return true
    }

    override func integrate(_ transaction: YTransaction, offset: Int) throws {
        if offset > 0 {
            guard let o = UInt(exactly: offset), o < length else {
                throw YIntegrationError.unexpectedCase
            }
            id.clock += o
            length -= o
        }
        try transaction.doc.store.addStruct(self)
    }
}

// MARK: - Skip

/// A gap the sender knows nothing about — yjs `Skip` (@10259). Content ref 10.
///
/// Skips are never integrated: the driver tests for them explicitly
/// (`integrateStructs`: `if (stackHead.constructor !== Skip)`) and steps over
/// them, so reaching `integrate` is `unexpectedCase` — exactly as in yjs.
final class YSkip: YStruct {
    override func mergeWith(_ right: YStruct) -> Bool {
        guard type(of: right) == YSkip.self else { return false }
        length += right.length
        return true
    }

    override func integrate(_ transaction: YTransaction, offset: Int) throws {
        throw YIntegrationError.unexpectedCase
    }
}

// MARK: - Item

/// What an item names as its parent. yjs types this `AbstractType<any> | ID | null`:
/// an `ID` before integration (a nested type, to be looked up), a type once
/// resolved, and nil when it should be copied from a neighbour — or when the item
/// turns out to be garbage.
enum YItemParent {
    case type(YType)
    case id(YID)
}

/// A single YATA operation — yjs `Item` (@9778).
public final class YItem: YStruct {
    /// The item originally to the left when this was created. Immutable identity
    /// for conflict resolution — not the same as `left`.
    public var origin: YID?
    /// The item currently to the left.
    public var left: YItem?
    /// The item currently to the right.
    public var right: YItem?
    /// The item originally to the right when this was created.
    var rightOrigin: YID?
    var parent: YItemParent?
    /// The map key this item is a value for, or nil when it is a list child.
    var parentSub: String?
    /// The id of the item `YUndoManager`'s `redoItem` re-created this one as (yjs
    /// `redone`); nil until then. `mergeWith` and `splitItem` carry it.
    var redone: YID?
    public var content: YContent

    /// The identity token of this item's `ContentFormat` value — yjs's attribute
    /// *value object*, the thing `cleanupFormattingGap` compares with `===`.
    ///
    /// **Not encoded.** A format item minted from an attribute value carries that
    /// value's token, so a restored/negated attribute stays `===` to the item it
    /// came from (yjs hands the same object to every `ContentFormat` it builds
    /// from it). A decoded item has none and gets its own on first use, which is
    /// yjs's post-round-trip behaviour: the encoder writes the JSON twice and the
    /// decoder builds two objects. `splitItem` copies it to the right half.
    var formatIdentity: YAttributeIdentity?

    /// This item's value token, minting one on first use so repeated reads agree.
    func resolvedFormatIdentity() -> YAttributeIdentity {
        if let formatIdentity { return formatIdentity }
        let token = YAttributeIdentity()
        formatIdentity = token
        return token
    }

    /// Runtime flags — yjs `Item.info`:
    /// bit1 `0x01` keep · bit2 `0x02` countable · bit3 `0x04` deleted · bit4 `0x08` marker.
    ///
    /// **Not** the wire info byte. `YItemRecord.info` (`YUpdateDecoder.swift`)
    /// encodes the content ref and the origin/parentSub presence bits for
    /// serialization; this one is local state. They share a name in yjs and mean
    /// different things.
    var info: UInt8

    init(
        id: YID, left: YItem?, origin: YID?, right: YItem?, rightOrigin: YID?,
        parent: YItemParent?, parentSub: String?, content: YContent
    ) {
        self.origin = origin
        self.left = left
        self.right = right
        self.rightOrigin = rightOrigin
        self.parent = parent
        self.parentSub = parentSub
        self.redone = nil
        self.content = content
        self.info = content.isCountable ? 0x02 : 0
        super.init(id: id, length: content.length)
    }

    // MARK: Flags

    var keep: Bool {
        get { info & 0x01 > 0 }
        set { if keep != newValue { info ^= 0x01 } }
    }

    var countable: Bool { info & 0x02 > 0 }

    public override var deleted: Bool { info & 0x04 > 0 }

    func markDeleted() { info |= 0x04 }

    public var marker: Bool {
        get { info & 0x08 > 0 }
        set { if marker != newValue { info ^= 0x08 } }
    }

    /// The parent as a resolved type, or nil if it is still an unresolved id.
    public var parentType: YType? {
        if case .type(let type) = parent { return type }
        return nil
    }

    /// yjs `get lastId` (@9825) — the id of this item's final unit.
    var lastId: YID {
        length == 1 ? id : YID(client: id.client, clock: id.clock + length - 1)
    }

    // MARK: Dependencies

    /// yjs `Item.getMissing` (@9883): report the client whose update we are still
    /// waiting on, or resolve `origin`/`rightOrigin`/`parent` into live references
    /// and return nil.
    ///
    /// Note this **mutates**: on the nil path it is the step that turns wire ids
    /// into pointers, splitting neighbours open as needed. The driver calls it
    /// exactly once per struct before `integrate`.
    override func getMissing(_ transaction: YTransaction, _ store: YStructStore) throws -> UInt? {
        if let origin, origin.client != id.client, origin.clock >= store.getState(origin.client) {
            return origin.client
        }
        if let rightOrigin, rightOrigin.client != id.client,
            rightOrigin.clock >= store.getState(rightOrigin.client)
        {
            return rightOrigin.client
        }
        if case .id(let parentID) = parent, id.client != parentID.client,
            parentID.clock >= store.getState(parentID.client)
        {
            return parentID.client
        }

        // We have all missing ids, now find the items.
        //
        // yjs assigns the resolved *struct* straight into `this.left`/`this.right`
        // — untyped JS, so a `GC` lands in an `Item`-typed field transiently. Swift's
        // fields are `YItem?`, so the raw structs are held alongside: they exist only
        // for the GC test below, after which `parent = nil` makes `integrate` mint a
        // GC and never read either field again.
        var leftStruct: YStruct?
        var rightStruct: YStruct?
        if let origin {
            let resolved = try YStructStore.getItemCleanEnd(transaction, store, origin)
            leftStruct = resolved
            self.left = resolved as? YItem
            // yjs reads `.lastId`, which is undefined on a GC and poisons `origin` —
            // harmlessly, since the GC test below then routes this item to the GC
            // branch without reading it. Leaving `origin` untouched there is the same
            // unread value, minus the undefined.
            if let leftItem = resolved as? YItem { self.origin = leftItem.lastId }
        }
        if let rightOrigin {
            let resolved = try YStructStore.getItemCleanStart(transaction, rightOrigin)
            rightStruct = resolved
            self.right = resolved as? YItem
            self.rightOrigin = resolved.id  // `.id` is on every struct, GC included
        }
        if leftStruct is YGC || rightStruct is YGC {
            // A neighbour was collected, so this item is garbage too — signalled to
            // `integrate` by clearing the parent, which mints a GC instead.
            parent = nil
        } else if parent == nil {
            // Only set parent if this shouldn't be garbage collected.
            if let left {
                parent = left.parent
                parentSub = left.parentSub
            } else if let right {
                parent = right.parent
                parentSub = right.parentSub
            }
        } else if case .id(let parentID) = parent {
            let parentItem = try store.getItem(parentID)
            if let parentItem = parentItem as? YItem, case .type(let type) = parentItem.content {
                parent = .type(type)
            } else {
                // yjs: a GC'd parent means this is garbage. It also reaches here for a
                // non-ContentType parent, where `(parentItem.content).type` is undefined
                // and yjs would carry `parent = undefined` — falsy, so `integrate` takes
                // the same GC branch. Clearing the parent is that outcome, spelled out.
                parent = nil
            }
        }
        return nil
    }

    // MARK: Integration — the YATA conflict loop

    /// yjs `Item.integrate` (@9947).
    ///
    /// **This is the algorithm.** It is transliterated line for line and must stay
    /// that way: every branch below decides where a concurrent insert lands, and a
    /// "cleaner" rewrite that disagrees with yjs on one ordering silently corrupts
    /// documents that real web clients then render. See `docs/architecture.md`,
    /// "The YATA conflict loop".
    override func integrate(_ transaction: YTransaction, offset: Int) throws {
        if offset > 0 {
            guard let o = UInt(exactly: offset), o < length else {
                throw YIntegrationError.unexpectedCase
            }
            id.clock += o
            let leftStruct = try YStructStore.getItemCleanEnd(
                transaction, transaction.doc.store, YID(client: id.client, clock: id.clock - 1))
            // yjs types this `Item` but does not require one: `getItemCleanEnd` (@3001)
            // declines to split a GC and returns it, and `.lastId` on a GC is `undefined`
            // rather than a throw. So a GC here is **not** an error — it is how a
            // partially-applied item whose predecessor was collected reaches the GC
            // branch below, and rejecting it threw away updates real yjs applies.
            self.left = leftStruct as? YItem
            // Leave `origin` alone for a GC. yjs poisons it with `undefined`; the only
            // reachable continuation is the GC branch, which never reads it.
            if let leftItem = leftStruct as? YItem { self.origin = leftItem.lastId }
            // ...but only when the parent is *also* gone. A GC proves its ops were
            // children of a collected type, so `getMissing` has already nil'd the parent
            // for any well-formed update — the two agree, and `guard let parent` below
            // mints the GC. They disagree only for forged bytes (a GC'd range under a
            // live root), and there yjs does **not** mint a GC: `if (this.parent)` is
            // still truthy, so it enters the conflict loop with `o = left.right ===
            // undefined` and throws on `o.origin`. Refusing here is that outcome.
            //
            // Worth being precise, because the first version of this comment was wrong:
            // `getMissing` resolves left/right from *origin*/*rightOrigin*, while this
            // block looks up `(client, clock + offset - 1)` — a different struct. Their
            // agreement is a property of well-formed input, not something yjs checks.
            if leftStruct is YItem == false, parent != nil {
                throw YIntegrationError.unexpectedCase
            }
            // `this.content = this.content.splice(offset)`: splice truncates the
            // receiver to the already-applied left half and returns the rest, which
            // the item then adopts — discarding the left half it just made.
            var remaining = content
            self.content = try remaining.splice(o)
            self.length -= o
        }

        guard let parent else {
            // Parent is not defined. Integrate GC struct instead.
            try YGC(id: id, length: length).integrate(transaction, offset: 0)
            return
        }
        // By construction `getMissing` has resolved the parent to a type before
        // `integrate` runs; an id here means the driver skipped that step.
        guard case .type(let parentType) = parent else { throw YIntegrationError.unexpectedCase }

        if (left == nil && (right == nil || right!.left != nil))
            || (left != nil && left!.right !== right)
        {
            var left = self.left
            var o: YItem?
            // Set o to the first conflicting item.
            if let left {
                o = left.right
            } else if let parentSub {
                o = parentType.map[parentSub]
                while let current = o, current.left != nil { o = current.left }
            } else {
                o = parentType.start
            }

            var conflictingItems = Set<ObjectIdentifier>()
            var itemsBeforeOrigin = Set<ObjectIdentifier>()
            // Let c in conflictingItems, b in itemsBeforeOrigin
            // ***{origin}bbbb{this}{c,b}{c,b}{o}***
            // Note that conflictingItems is a subset of itemsBeforeOrigin
            while let current = o, current !== self.right {
                itemsBeforeOrigin.insert(ObjectIdentifier(current))
                conflictingItems.insert(ObjectIdentifier(current))
                // `compareIDs` is exactly Optional<YID> equality: nil == nil is true,
                // nil == some is false, and equal fields compare equal.
                if self.origin == current.origin {
                    // case 1
                    if current.id.client < self.id.client {
                        left = current
                        conflictingItems.removeAll()
                    } else if self.rightOrigin == current.rightOrigin {
                        // this and o are conflicting and point to the same integration
                        // points. The id decides which item comes first. Since this is to
                        // the left of o, we can break here.
                        break
                    }
                    // else, o might be integrated before an item that this conflicts
                    // with. If so, we will find it in the next iterations.
                } else if let originStruct = try current.origin.map({
                    // `getItem`, not `getItemCleanEnd` — we don't want / need to split.
                    // A GC here is simply absent from both sets, which is what JS's
                    // reference-identity `Set.has` also reports.
                    try transaction.doc.store.getItem($0)
                }), itemsBeforeOrigin.contains(ObjectIdentifier(originStruct)) {
                    // case 2
                    if !conflictingItems.contains(ObjectIdentifier(originStruct)) {
                        left = current
                        conflictingItems.removeAll()
                    }
                } else {
                    break
                }
                o = current.right
            }
            self.left = left
        }

        // Reconnect left/right + update parent map/start if necessary.
        if let left {
            let right = left.right
            self.right = right
            left.right = self
        } else {
            var r: YItem?
            if let parentSub {
                r = parentType.map[parentSub]
                while let current = r, current.left != nil { r = current.left }
            } else {
                r = parentType.start
                parentType.start = self
            }
            self.right = r
        }

        if let right {
            right.left = self
        } else if let parentSub {
            // Set as current parent value if right === null and this is parentSub.
            parentType.map[parentSub] = self
            // This is the current attribute value of parent. Delete right.
            left?.delete(transaction)
        }

        // Adjust length of parent.
        if parentSub == nil, countable, !deleted {
            parentType.length += length
        }
        try transaction.doc.store.addStruct(self)
        content.integrate(transaction, item: self)
        // Add parent to transaction.changed.
        transaction.addChangedType(parentType, parentSub: parentSub)
        if (parentType.item != nil && parentType.item!.deleted) || (parentSub != nil && right != nil) {
            // Delete if parent is deleted or if this is not the current attribute
            // value of parent.
            delete(transaction)
        }
    }

    // MARK: Merging

    /// yjs `Item.mergeWith` (@9830) — absorb the immediately following item.
    ///
    /// Every clause is load-bearing: two items merge only when they are the same
    /// client's adjacent clocks, agree on both integration points, share a delete
    /// state, and hold content that concatenates. `content.mergeWith` is last
    /// because it *mutates* — Swift's `&&` short-circuits exactly like JS's, so it
    /// runs only once every other clause has passed.
    override func mergeWith(_ right: YStruct) -> Bool {
        guard let right = right as? YItem else { return false }
        guard right.origin == lastId,
            self.right === right,
            rightOrigin == right.rightOrigin,
            id.client == right.id.client,
            id.clock + length == right.id.clock,
            deleted == right.deleted,
            redone == nil,
            right.redone == nil,
            content.ref == right.content.ref
        else { return false }

        var merged = content
        guard merged.mergeWith(right.content) else { return false }
        content = merged

        // yjs updates any search marker pointing at the forgotten item. We never
        // create markers (see YType._searchMarker), so this loop never runs — it is
        // kept so the transliteration stays line-comparable with the source.
        if let searchMarker = parentType?._searchMarker {
            for marker in searchMarker where marker.p === right {
                marker.p = self
                if !deleted, countable { marker.index -= length }
            }
        }
        if right.keep { keep = true }
        self.right = right.right
        self.right?.left = self
        length += right.length
        return true
    }

    // MARK: Deletion

    /// yjs `Item.delete` (@9911) — mark deleted, shrink the parent, record the
    /// range on the transaction, and let the content tear down its sub-tree.
    ///
    /// yjs recurses through the content (`content.delete` → `ContentType.delete` →
    /// `YType.deleteChildren` → `Item.delete`), one native stack frame per
    /// `ContentType` nesting level. That depth is attacker-controlled on an inbound
    /// update, and a deep chain overflows the native stack — an uncatchable machine
    /// fault, not a throw, so it slips past `DocumentReplicaSession.integrate`'s fail-safe `catch`.
    /// Bound the descent: past `maxTypeNestingDepth`, stop descending and flag the
    /// transaction. `cleanupTransactions` — the one site every transaction is
    /// drained through — converts the flag into a thrown `recursionLimitExceeded`,
    /// so the half-marked replica is destroyed and fail-safed, never observed.
    /// `delete` is a **non-throwing** override of `YStruct.delete`, so it cannot
    /// throw directly (that would ripple to `YGC`/`YSkip` and every delete call
    /// site); the flag is the signal. Everything above the guard — the mark, the
    /// delete-set range, the changed-type record — already ran, so for every input
    /// below the cap this is pure bookkeeping and the visit order is unchanged.
    override func delete(_ transaction: YTransaction) {
        guard !deleted else { return }
        // yjs dereferences `parent` unguarded here; it is a resolved type for every
        // item that reached the store, so the optional chain is the same behavior.
        if countable, parentSub == nil {
            parentType?.length -= length
        }
        markDeleted()
        transaction.deleteSet.add(client: id.client, clock: id.clock, length: length)
        if let parentType { transaction.addChangedType(parentType, parentSub: parentSub) }
        guard transaction.enterDeleteRecursion() else {
            transaction.recursionLimitExceeded = true
            return
        }
        defer { transaction.exitDeleteRecursion() }
        content.delete(transaction)
    }

    // MARK: Garbage collection

    /// yjs `Item.gc(store, parentGCd)` (yjs.cjs @10162) — collect a *deleted* item.
    ///
    /// `content.gc` recurses into a `ContentType`'s children (each becomes a `GC`
    /// via `parentGCd: true`). When `parentGCd`, this item is itself replaced by a
    /// `GC` struct; otherwise (the top-level `tryGcDeleteSet` path) its content
    /// becomes a `ContentDeleted` tombstone, which the following merge then
    /// coalesces with adjacent tombstones. A non-deleted item here is malformed —
    /// yjs throws `unexpectedCase`, and so do we (a trap would be a remote crash).
    ///
    /// `depth` bounds the descent symmetrically with `YItem.delete`. A delete set
    /// ordered innermost-clock-first can mark a deep chain deleted with only
    /// *shallow* per-item delete cascades (each item's children are already
    /// deleted, so `deleteChildren` never recurses), slipping past the delete-side
    /// cap — but leaves a fully-deleted deep chain that `tryGcDeleteSet` then
    /// recurses through here. `gc` is already `throws`, so refuse directly. yjs
    /// throws its own stack-overflow `RangeError` on the same descent; both reject
    /// and survive.
    func gc(_ store: YStructStore, parentGCd: Bool, depth: Int = 0) throws {
        guard deleted else { throw YIntegrationError.unexpectedCase }
        // `depth` is the item's own nesting level (top-level entry is 0, matching
        // the delete counter's pre-increment value at the same level). The strict
        // `<` mirrors `enterDeleteRecursion`'s `deleteRecursionDepth < cap`, so the
        // two cascades refuse a chain at the *same* depth regardless of delete-set
        // ordering — outermost-first (delete path) and innermost-first (gc path)
        // agree.
        guard depth < YTransaction.maxTypeNestingDepth else {
            throw YIntegrationError.recursionLimitExceeded
        }
        try content.gc(store, depth: depth)
        if parentGCd {
            try store.replaceStruct(self, with: YGC(id: id, length: length))
        } else {
            content = .deleted(len: length)
        }
    }
}

// MARK: - Undo support

extension YItem {
    /// yjs `isParentOf` (@2120) — whether `parent` is an ancestor of `child`.
    static func isParentOf(_ parent: YType, _ child: YItem?) -> Bool {
        var child = child
        while let current = child {
            if current.parentType === parent { return true }
            child = current.parentType?.item
        }
        return false
    }

    /// yjs `keepItem` (@9596) — set (or release) `keep` on `item` and its
    /// ancestors, so `tryGcDeleteSet` leaves content an undo can still restore.
    /// Runtime state only: it is never encoded.
    static func keepItem(_ item: YItem?, _ keep: Bool) {
        var item = item
        while let current = item, current.keep != keep {
            current.keep = keep
            item = current.parentType?.item
        }
    }

    /// yjs `redoItem` (@9671) — re-create a deleted `item` at its old position as a
    /// new local item, redoing its deleted parent first when that is undone in the
    /// same step. Returns nil when it cannot be redone: the parent stays deleted,
    /// or (map entries) a remote change replaced the value since.
    ///
    /// `redoitems` holds `ObjectIdentifier`s where yjs holds a `Set<Item>`. A
    /// list neighbour whose `redone` target was gc'd (possible only after `clear()`)
    /// is skipped as untraceable, where yjs would read `.parent` off a `GC` and throw.
    static func redoItem(
        _ transaction: YTransaction, _ item: YItem, _ redoitems: Set<ObjectIdentifier>,
        _ itemsToDelete: YDeleteSet, _ ignoreRemoteMapChanges: Bool, _ um: YUndoManager
    ) throws -> YStruct? {
        let doc = transaction.doc
        let store = doc.store
        let ownClientID = doc.clientID
        if let redone = item.redone {
            return try YStructStore.getItemCleanStart(transaction, redone)
        }
        guard let itemParent = item.parentType else { throw YIntegrationError.unexpectedCase }
        var parentItem = itemParent.item
        var left: YItem?
        var right: YItem?
        // Make sure that the parent is redone.
        if var parent = parentItem, parent.deleted {
            // Try to undo the parent if it will be undone anyway.
            if parent.redone == nil {
                if !redoitems.contains(ObjectIdentifier(parent)) { return nil }
                if try redoItem(transaction, parent, redoitems, itemsToDelete, ignoreRemoteMapChanges, um) == nil {
                    return nil
                }
            }
            while let redone = parent.redone {
                guard let next = try YStructStore.getItemCleanStart(transaction, redone) as? YItem else {
                    throw YIntegrationError.unexpectedCase
                }
                parent = next
            }
            parentItem = parent
        }
        let parentType: YType
        if let parentItem {
            guard case .type(let type) = parentItem.content else { throw YIntegrationError.unexpectedCase }
            parentType = type
        } else {
            parentType = itemParent
        }
        // The next item whose parent is `parentItem`, following `redone` from `start`.
        func trace(_ start: YItem) throws -> YItem? {
            var trace: YItem? = start
            while let current = trace, current.parentType?.item !== parentItem {
                trace = try current.redone.flatMap { try YStructStore.getItemCleanStart(transaction, $0) as? YItem }
            }
            return trace
        }

        if let parentSub = item.parentSub {
            right = nil
            if item.right != nil, !ignoreRemoteMapChanges {
                left = item
                // Iterate right while right is in itemsToDelete. If it is intended to
                // delete right while item is redone, item should replace right.
                while let current = left, let next = current.right,
                    next.redone != nil || itemsToDelete.isDeleted(next.id)
                        || um.undoStack.contains(where: { $0.deletions.isDeleted(next.id) })
                        || um.redoStack.contains(where: { $0.deletions.isDeleted(next.id) })
                {
                    left = next
                    // Follow redone.
                    while let current = left, let redone = current.redone {
                        // A gc'd target: yjs reads `GC.right` as undefined and refuses below.
                        guard let next = try YStructStore.getItemCleanStart(transaction, redone) as? YItem else {
                            return nil
                        }
                        left = next
                    }
                }
                // Not redoable: it conflicts with a change from another client.
                if left?.right != nil { return nil }
            } else {
                left = parentType.map[parentSub]
            }
            // Drop a cross-parent left so its origin doesn't mislead the remote (yjs#757).
            if let current = left, current.parentType?.item !== parentItem {
                left = parentType.map[parentSub]
            }
        } else {
            // An array item: insert at the old position.
            left = item.left
            right = item
            // Find the next cloned redo items.
            while let current = left {
                if let traced = try trace(current) {
                    left = traced
                    break
                }
                left = current.left
            }
            while let current = right {
                if let traced = try trace(current) {
                    right = traced
                    break
                }
                right = current.right
            }
        }
        let redoneItem = YItem(
            id: YID(client: ownClientID, clock: store.getState(ownClientID)),
            left: left, origin: left?.lastId, right: right, rightOrigin: right?.id,
            parent: .type(parentType), parentSub: item.parentSub, content: item.content.copy())
        // yjs's `ContentFormat.copy` shares the value object, so the copy stays `===`.
        if case .format = item.content { redoneItem.formatIdentity = item.resolvedFormatIdentity() }
        item.redone = redoneItem.id
        keepItem(redoneItem, true)
        try redoneItem.integrate(transaction, offset: 0)
        return redoneItem
    }
}
