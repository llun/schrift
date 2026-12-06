import Foundation

/// A native block's address in one replica: the replica generation (one per
/// engine/index, so a handle never addresses another replica) and the
/// integrated container item's identity. The string id is link metadata,
/// not the sole address: a move is a clone, so the same string id names a
/// new item afterwards.
public struct NativeBlockHandle: Equatable, Hashable, Sendable {
    public var generation: UUID
    public var itemID: YID
    public var stringID: String
}

/// One block of the native tree projection, in preorder: the classic
/// per-block projection plus its depth and parent.
public struct NativeBlockSnapshot: Equatable, Sendable {
    public var handle: NativeBlockHandle
    public var block: ProjectedBlock
    public var depth: Int
    var parentHandle: NativeBlockHandle?
    /// The bounded preview of a block the surface does not render as text
    /// (PR06e), read with the block; nil for prose.
    public var preview: NativeBlockPreview? = nil

    public var id: String { block.id }
    public var parentID: String? { parentHandle?.stringID }

    public init(
        handle: NativeBlockHandle, block: ProjectedBlock, depth: Int, parentHandle: NativeBlockHandle? = nil,
        preview: NativeBlockPreview? = nil
    ) {
        self.handle = handle
        self.block = block
        self.depth = depth
        self.parentHandle = parentHandle
        self.preview = preview
    }
}
