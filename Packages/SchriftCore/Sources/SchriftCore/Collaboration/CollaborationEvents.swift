import Foundation

/// Why a collaboration socket ended — the signal the session layer uses to
/// decide between tearing down and reconnecting.
public enum CollaborationDisconnect: Equatable, Sendable {
    /// The server closed with 1000. y-provider does this on a *permission* change
    /// (its reset-connections), and the web treats it as terminal: refetch the
    /// document + abilities, no auto-reconnect. So this is **not** a reconnect
    /// candidate.
    case permissionsReset
    /// We closed the socket ourselves (suspend / teardown), signalled with 1001.
    /// The session meant to stop, so it must not reconnect.
    case selfClosed
    /// A transport error, an abnormal close, or any other code but 1000 and 1009 — a
    /// reconnect candidate, subject to the session's backoff.
    case transient
    /// One message was too large: the peer's, over `URLSessionWebSocket.maximumMessageSize`, or
    /// ours, refused with a 1009 close. A fresh dial would carry the same message, so this is
    /// recovered a bounded number of times, never for ever.
    case messageTooLarge

    /// URLSession fails the receive of an oversized message with POSIX `EMSGSIZE`.
    static func isMessageTooLarge(_ error: any Error) -> Bool {
        let error = error as NSError
        return error.domain == NSPOSIXErrorDomain && error.code == Int(EMSGSIZE)
    }

    /// Classifies a close observed *from the peer* (i.e. not our own close).
    /// 1000 carries the terminal permission-reset meaning and 1009 a refused
    /// message; everything else — an error (`.invalid` close code), an abnormal
    /// 1006, a server 1001 — is treated as transient so the session may retry.
    /// URLSession has the close code by the time the receive fails (seen with a
    /// 1009 close: the receive fails with POSIX 57). A self-close is recognised
    /// by the transport before this is consulted, never here (our 1001 and a
    /// server's 1001 are indistinguishable by close code alone).
    public static func classify(closeCode: URLSessionWebSocketTask.CloseCode) -> CollaborationDisconnect {
        switch closeCode {
        case .normalClosure: .permissionsReset
        // 1009: the server (or a proxy) refused a message of ours as too large; it would again.
        case .messageTooBig: .messageTooLarge
        default: .transient
        }
    }
}

/// One event surfaced by `CollaborationTransport.start()`.
public enum CollaborationEvent: Equatable, Sendable {
    /// A decoded logical frame. The transport removes the selected wire framing
    /// (Hocuspocus document prefix or plain y-websocket type). Undecodable frames
    /// are dropped; unknown types are tolerated, never fatal.
    case message(HocuspocusMessage)
    /// The socket ended; the stream finishes immediately after this event.
    case disconnected(CollaborationDisconnect)
}
