/// The native awareness controller's inbound bounds, shared with the pure fold
/// (`updatedPeers`) so both apply the same limits.
public enum AwarenessLimits {
    public static let maxStateBytes = 8_192
    public static let maxPeers = 64
}
