import AppKit
import Foundation

/// edrgen — macOS HDR Test Pattern Generator for DisplayCAL.
///
/// Usage:
///   swift run edrgen
///
/// CLI commands (entered on stdin while running):
///   resolve_hdr [host[:port]]   connect to DisplayCAL as HDR TPG (default 127.0.0.1:20002)
///   resolve_sdr [host[:port]]   connect as SDR TPG
///   maxcll <nits>               set HDR MaxCLL static metadata (0..10000), -1 to unset
///   maxcll <nits> <minNits>     ... with optional minimum luminance
///   disconnect                  drop the current connection
///   fullscreen                  toggle full-screen
///   quit                        exit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    var view: MetalHostView!
    var renderer: Renderer!
    var client: ResolveClient?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        window = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "edrgen"
        window.center()
        window.isReleasedWhenClosed = false

        view = MetalHostView(frame: frame)
        window.contentView = view
        renderer = Renderer(view: view)
        renderer.start()

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        FileHandle.standardError.write(Data(
            "edrgen ready. enter `resolve_hdr` or `resolve_sdr` to connect.\n".utf8
        ))
    }

    func handleCommand(_ line: String) {
        let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard let cmd = parts.first else {
            renderer.clearPattern()
            return
        }
        let args = Array(parts.dropFirst())

        switch cmd {
        case "resolve_hdr":
            startResolve(args: args, isHDR: true)
        case "resolve_sdr":
            startResolve(args: args, isHDR: false)
        case "disconnect":
            client?.disconnect()
            client = nil
            renderer.clearPattern()
            log("disconnected")
        case "maxcll":
            handleMaxCLL(args)
        case "fullscreen":
            window.toggleFullScreen(nil)
        case "quit", "exit":
            NSApp.terminate(nil)
        default:
            log("unknown command: \(cmd)")
        }
    }

    private func startResolve(args: [String], isHDR: Bool) {
        client?.disconnect()
        client = nil

        let endpoint = args.first ?? "127.0.0.1"
        let (host, port) = parseEndpoint(endpoint)

        renderer.setMode(isHDR: isHDR)
        let c = ResolveClient()
        client = c
        c.connect(
            host: host,
            port: port,
            onPattern: { [weak self] pattern in
                Task { @MainActor in
                    self?.renderer.setPattern(
                        patch: pattern.patch,
                        background: pattern.background,
                        rect: pattern.rect
                    )
                }
            },
            onLog: { msg in
                FileHandle.standardError.write(Data("[edrgen] \(msg)\n".utf8))
            },
            onClose: { [weak self] err in
                Task { @MainActor in
                    if let err { self?.log("connection closed: \(err)") }
                    else { self?.log("connection closed") }
                    self?.client = nil
                }
            }
        )
        log("connecting to \(host):\(port) (\(isHDR ? "HDR" : "SDR"))...")
    }

    private func handleMaxCLL(_ args: [String]) {
        guard let first = args.first, let v = Float(first) else {
            log("usage: maxcll <nits>  (-1 to unset)")
            return
        }
        if v < 0 {
            renderer.setHDRMetadata(maxCLL: nil)
            log("maxcll: cleared HDR metadata")
            return
        }
        guard v <= 10000 else {
            log("maxcll: must be 0..10000 nits")
            return
        }
        let minLum: Float = (args.count >= 2 ? Float(args[1]) : nil) ?? 0.0
        renderer.setHDRMetadata(maxCLL: v, minLuminance: minLum)
        log("maxcll: max=\(v) nits, min=\(minLum) nits")
    }

    nonisolated private func log(_ msg: String) {
        FileHandle.standardError.write(Data("[edrgen] \(msg)\n".utf8))
    }
}

private func parseEndpoint(_ s: String) -> (host: String, port: UInt16) {
    if let colon = s.lastIndex(of: ":"),
       let port = UInt16(s[s.index(after: colon)...]) {
        return (String(s[s.startIndex..<colon]), port)
    }
    return (s, 20002)
}

// MARK: - Stdin reader

@MainActor
private func startStdinLoop(delegate: AppDelegate) {
    DispatchQueue.global(qos: .utility).async {
        while let line = readLine(strippingNewline: true) {
            DispatchQueue.main.async {
                delegate.handleCommand(line)
            }
        }
    }
}

// MARK: - Entry point

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)

    DispatchQueue.main.async {
        startStdinLoop(delegate: delegate)
    }

    app.run()
}
