import Foundation
import Network
import Darwin

final class LinkServer {

    enum StartError: Error {
        case invalidPort
        case portInUse(UInt16)
        case invalidBindAddress(String)
        case unknown(Error)
    }

    private(set) var isRunning: Bool = false
    private(set) var currentPort: UInt16?
    private(set) var bindAddress: String?
    var onStateChange: (() -> Void)?

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "app.zensync.linkserver")

    // MARK: - Public

    /// `bindAddress` nil (default) listens on all interfaces; e.g. "127.0.0.1" keeps it local-only.
    func start(port: Int, bindAddress: String? = nil, completion: @escaping (Result<Void, StartError>) -> Void) {
        guard port >= 1024 && port <= 65535 else {
            completion(.failure(.invalidPort))
            return
        }

        let nwPort = NWEndpoint.Port(integerLiteral: UInt16(port))

        let newListener: NWListener
        do {
            if let address = bindAddress?.trimmingCharacters(in: .whitespacesAndNewlines), !address.isEmpty {
                guard IPv4Address(address) != nil || IPv6Address(address) != nil else {
                    Logger.shared.log("LinkServer: serverBindAddress \"\(address)\" is not an IP address", level: .error)
                    completion(.failure(.invalidBindAddress(address)))
                    return
                }
                let params = NWParameters.tcp
                params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(address), port: nwPort)
                newListener = try NWListener(using: params)
                self.bindAddress = address
            } else {
                newListener = try NWListener(using: .tcp, on: nwPort)
                self.bindAddress = nil
            }
        } catch {
            Logger.shared.log("LinkServer: failed to create listener on port \(port): \(error)", level: .error)
            completion(.failure(.unknown(error)))
            return
        }

        newListener.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.isRunning = true
                self.currentPort = nwPort.rawValue
                Logger.shared.log("LinkServer: ready on \(self.bindAddress ?? "*"):\(nwPort.rawValue)")
                completion(.success(()))
                self.onStateChange?()
            case .failed(let err):
                let mapped: StartError
                if case NWError.posix(let code) = err, code == .EADDRINUSE {
                    mapped = .portInUse(nwPort.rawValue)
                } else {
                    mapped = .unknown(err)
                }
                self.isRunning = false
                self.currentPort = nil
                newListener.cancel()
                self.listener = nil
                Logger.shared.log("LinkServer: bind failed on port \(nwPort.rawValue): \(err)", level: .error)
                completion(.failure(mapped))
                self.onStateChange?()
            case .cancelled:
                self.isRunning = false
                self.currentPort = nil
                Logger.shared.log("LinkServer: cancelled")
                self.onStateChange?()
            case .setup:
                Logger.shared.log("LinkServer: setup", level: .info)
            case .waiting(let err):
                Logger.shared.log("LinkServer: waiting (\(err))", level: .info)
            @unknown default:
                Logger.shared.log("LinkServer: unknown state", level: .info)
            }
        }

        newListener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }

        self.listener = newListener
        newListener.start(queue: queue)
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    // MARK: - Connection handling

    private func accept(_ connection: NWConnection) {
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let conn = connection else { return }
            switch state {
            case .ready:
                self?.receiveRequest(on: conn)
            case .failed(let err):
                Logger.shared.log("LinkServer: connection failed: \(err)", level: .warning)
                conn.cancel()
            case .cancelled:
                break
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func receiveRequest(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] _, _, _, _ in
            // We don't parse the request — serve the same file for any request.
            self?.sendResponse(on: connection)
        }
    }

    private func sendResponse(on connection: NWConnection) {
        let fileURL = LinkExporter.zenLinksFolder.appendingPathComponent("index.html")
        let fileData = (try? Data(contentsOf: fileURL)) ?? Data()

        let bodyData: Data
        if fileData.isEmpty {
            Logger.shared.log("LinkServer: index.html missing or empty, serving placeholder", level: .warning)
            bodyData = Data(LinkServer.placeholderHTML.utf8)
        } else {
            bodyData = fileData
            Logger.shared.log("LinkServer: served index.html (\(bodyData.count) bytes)")
        }

        let header = "HTTP/1.1 200 OK\r\n" +
            "Content-Type: text/html; charset=utf-8\r\n" +
            "Content-Length: \(bodyData.count)\r\n" +
            "Cache-Control: no-store\r\n" +
            "Connection: close\r\n" +
            "\r\n"

        var responseData = Data(header.utf8)
        responseData.append(bodyData)

        connection.send(content: responseData, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - LAN IP

    static func lanIPv4() -> String? {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else { return nil }
        defer { freeifaddrs(ifaddrPtr) }

        var candidates: [(name: String, ip: String)] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            let isUp = (flags & IFF_UP) != 0
            if !isLoopback && isUp,
               let sa = current.pointee.ifa_addr,
               sa.pointee.sa_family == UInt8(AF_INET) {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                getnameinfo(sa, socklen_t(sa.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST)
                let ip = String(cString: hostname)
                let name = String(cString: current.pointee.ifa_name)
                candidates.append((name: name, ip: ip))
            }
            ptr = current.pointee.ifa_next
        }

        return candidates.first(where: { $0.name == "en0" || $0.name == "en1" })?.ip
            ?? candidates.first?.ip
    }

    // MARK: - Placeholder

    private static let placeholderHTML: String = """
    <!DOCTYPE html>
    <html lang="en">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>ZenLinks</title>
    <style>
      html, body { margin: 0; padding: 0; height: 100%; }
      body {
        background: #1a1a2e;
        color: #f5f5f7;
        font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
        display: flex;
        align-items: center;
        justify-content: center;
        text-align: center;
        padding: 24px;
        box-sizing: border-box;
      }
      .wrap { max-width: 480px; }
      h1 { font-size: 2.2rem; margin: 0 0 0.5rem; letter-spacing: -0.02em; }
      h2 { font-size: 1.1rem; font-weight: 500; opacity: 0.75; margin: 0 0 1.5rem; }
      p  { font-size: 1rem; line-height: 1.5; opacity: 0.85; margin: 0; }
    </style>
    </head>
    <body>
      <div class="wrap">
        <h1>ZenLinks</h1>
        <h2>No links yet</h2>
        <p>Open ZenSync on your Mac and click &ldquo;Push to iCloud&rdquo; to publish your Zen Browser pinned and essential tabs here.</p>
      </div>
    </body>
    </html>
    """
}
