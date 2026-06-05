import Foundation
import Network

/// Parsed pattern data from a Resolve XML message.
struct ResolvePattern: Sendable {
    var patch: (r: Int, g: Int, b: Int, bits: Int)
    var background: (r: Int, g: Int, b: Int, bits: Int)?
    var rect: (x: Float, y: Float, cx: Float, cy: Float)
}

/// TCP client that connects to DisplayCAL acting as a Resolve TPG server.
///
/// Wire format: 4-byte big-endian uint32 length prefix, then UTF-8 XML payload.
/// DisplayCAL sends two messages per measurement (LS 8-bit and CM 10-bit form);
/// this client parses both and forwards each as a `ResolvePattern`.
final class ResolveClient {
    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "edrgen.resolve")
    private var stopped = false

    func connect(
        host: String,
        port: UInt16,
        onPattern: @escaping @Sendable (ResolvePattern) -> Void,
        onLog: @escaping @Sendable (String) -> Void,
        onClose: @escaping @Sendable (Error?) -> Void
    ) {
        let nwHost = NWEndpoint.Host(host)
        let nwPort = NWEndpoint.Port(integerLiteral: port)
        let conn = NWConnection(host: nwHost, port: nwPort, using: .tcp)
        self.connection = conn

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                onLog("connected to \(host):\(port)")
                self.receiveLength(onPattern: onPattern, onLog: onLog, onClose: onClose)
            case .failed(let err):
                onLog("connection failed: \(err)")
                onClose(err)
            case .cancelled:
                if !self.stopped { onClose(nil) }
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    func disconnect() {
        stopped = true
        connection?.cancel()
        connection = nil
    }

    private func receiveLength(
        onPattern: @escaping @Sendable (ResolvePattern) -> Void,
        onLog: @escaping @Sendable (String) -> Void,
        onClose: @escaping @Sendable (Error?) -> Void
    ) {
        guard let conn = connection else { return }
        conn.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error {
                onLog("recv length error: \(error)")
                onClose(error)
                return
            }
            guard let data, data.count == 4 else {
                if isComplete { onClose(nil) }
                return
            }
            let len = data.withUnsafeBytes { ptr -> UInt32 in
                let raw = ptr.load(as: UInt32.self)
                return UInt32(bigEndian: raw)
            }
            if len == 0 || len > 1_000_000 {
                onLog("invalid length \(len), closing")
                self.connection?.cancel()
                onClose(nil)
                return
            }
            self.receiveBody(length: Int(len), onPattern: onPattern, onLog: onLog, onClose: onClose)
        }
    }

    private func receiveBody(
        length: Int,
        onPattern: @escaping @Sendable (ResolvePattern) -> Void,
        onLog: @escaping @Sendable (String) -> Void,
        onClose: @escaping @Sendable (Error?) -> Void
    ) {
        guard let conn = connection else { return }
        conn.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error {
                onLog("recv body error: \(error)")
                onClose(error)
                return
            }
            guard let data, data.count == length else {
                if isComplete { onClose(nil) }
                return
            }
            if let xml = String(data: data, encoding: .utf8),
               let pattern = parseResolveXML(xml) {
                onPattern(pattern)
            } else {
                onLog("failed to parse XML (\(length) bytes)")
            }
            self.receiveLength(onPattern: onPattern, onLog: onLog, onClose: onClose)
        }
    }
}

// MARK: - XML parsing

/// Parse a Resolve XML payload (either LS or CM form). Returns nil if essential fields are missing.
func parseResolveXML(_ xml: String) -> ResolvePattern? {
    let isLS = xml.contains("<rectangle")

    guard let r = intAttr(xml, tag: "color", attr: "red"),
          let g = intAttr(xml, tag: "color", attr: "green"),
          let b = intAttr(xml, tag: "color", attr: "blue"),
          let geomX = floatAttr(xml, tag: "geometry", attr: "x"),
          let geomY = floatAttr(xml, tag: "geometry", attr: "y"),
          let geomW = floatAttr(xml, tag: "geometry", attr: "cx"),
          let geomH = floatAttr(xml, tag: "geometry", attr: "cy")
    else {
        return nil
    }
    let bits = intAttr(xml, tag: "color", attr: "bits") ?? (isLS ? 8 : 10)

    var bg: (r: Int, g: Int, b: Int, bits: Int)?
    if let br = intAttr(xml, tag: "background", attr: "red"),
       let bgreen = intAttr(xml, tag: "background", attr: "green"),
       let bb = intAttr(xml, tag: "background", attr: "blue") {
        let bgBits = intAttr(xml, tag: "background", attr: "bits") ?? bits
        bg = (br, bgreen, bb, bgBits)
    }

    return ResolvePattern(
        patch: (r, g, b, bits),
        background: bg,
        rect: (geomX, geomY, geomW, geomH)
    )
}

private func intAttr(_ xml: String, tag: String, attr: String) -> Int? {
    guard let s = stringAttr(xml, tag: tag, attr: attr) else { return nil }
    return Int(s)
}

private func floatAttr(_ xml: String, tag: String, attr: String) -> Float? {
    guard let s = stringAttr(xml, tag: tag, attr: attr) else { return nil }
    return Float(s)
}

private func stringAttr(_ xml: String, tag: String, attr: String) -> String? {
    guard let tagStart = xml.range(of: "<\(tag)") else { return nil }
    guard let tagEnd = xml.range(of: ">", range: tagStart.upperBound..<xml.endIndex) else { return nil }
    let scope = xml[tagStart.upperBound..<tagEnd.lowerBound]
    let needle = "\(attr)=\""
    guard let aStart = scope.range(of: needle) else { return nil }
    guard let aEnd = scope.range(of: "\"", range: aStart.upperBound..<scope.endIndex) else { return nil }
    return String(scope[aStart.upperBound..<aEnd.lowerBound])
}
