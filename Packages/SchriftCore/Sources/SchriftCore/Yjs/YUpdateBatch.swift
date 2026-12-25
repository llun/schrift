import Foundation

/// Consecutive Yjs v1 updates joined into fewer, larger ones, so typing journaled
/// one keystroke at a time is not sent one request at a time.
///
/// Not yjs `mergeUpdates`: a client's structs are only joined where one update
/// starts exactly at the clock the last ended on, so no struct is ever sliced,
/// dropped or covered by a `Skip`. Anything else starts a new group, and an update
/// that does not re-encode to its own bytes, or lists a client twice, travels alone and untouched.
enum YUpdateBatch {
    struct Group: Equatable {
        /// How many of the input updates, in order, this one carries.
        let count: Int
        let update: Data
    }

    /// `byteLimit` bounds the sum of the joined updates; a single larger update is its own group.
    static func groups(_ updates: [Data], byteLimit: Int) -> [Group] {
        var groups: [Group] = []
        var open = Joiner()

        func close() {
            if let group = open.group { groups.append(group) }
            open = Joiner()
        }
        for data in updates {
            guard let update = try? YUpdateDecoder.decode(data), YUpdateReencoder.encode(update) == data,
                Set(update.blocks.map(\.client)).count == update.blocks.count
            else {
                close()
                groups.append(Group(count: 1, update: data))
                continue
            }
            if !open.accepts(update, byteCount: data.count, byteLimit: byteLimit) { close() }
            open.append(update, data: data)
        }
        close()
        return groups
    }

    private struct Joiner {
        private var count = 0
        private var bytes = 0
        private var first = Data()
        private var structs: [UInt: [YStructRecord]] = [:]
        /// The clock after each client's last joined struct.
        private var ends: [UInt: UInt] = [:]
        private var deletes = YDeleteSet()

        func accepts(_ update: YUpdate, byteCount: Int, byteLimit: Int) -> Bool {
            guard count > 0 else { return true }
            guard bytes + byteCount <= byteLimit else { return false }
            return update.blocks.allSatisfy { block in
                guard let start = block.structs.first?.clock, let end = ends[block.client] else { return true }
                return start == end
            }
        }

        mutating func append(_ update: YUpdate, data: Data) {
            if count == 0 { first = data }
            count += 1
            bytes += data.count
            for block in update.blocks {
                guard let last = block.structs.last else { continue }
                structs[block.client, default: []].append(contentsOf: block.structs)
                ends[block.client] = last.clock + last.length
            }
            for block in update.deleteSet {
                for range in block.ranges {
                    deletes.add(client: block.client, clock: range.clock, length: range.length)
                }
            }
        }

        var group: Group? {
            guard count > 1 else { return count == 1 ? Group(count: 1, update: first) : nil }
            var deletes = deletes
            deletes.sortAndMerge()
            // Higher client ids first, as yjs writes them.
            let blocks = structs.keys.sorted(by: >).map { YClientBlock(client: $0, structs: structs[$0]!) }
            return Group(
                count: count,
                update: YUpdateReencoder.encode(
                    YUpdate(blocks: blocks, deleteSet: YStateEncoder.deleteBlocks(deletes))))
        }
    }
}
