import Combine
import Foundation
import Network
import Photos

struct NXPhoto: Identifiable, Hashable {
    let id = UUID()
    let name: String
    let fullURL: URL
    let thumbURL: URL?
    let isVideo: Bool
    let date: String
}

enum CameraError: LocalizedError {
    case noWiFiAddress
    case handshakeFailed
    case noPhotoService
    case badResponse

    var errorDescription: String? {
        switch self {
        case .noWiFiAddress: return "Join the camera's Wi-Fi network in Settings first (for example AP_NX500)."
        case .handshakeFailed: return "The camera didn't answer. Turn on MobileLink on the camera and try again."
        case .noPhotoService: return "The camera didn't offer a photo list."
        case .badResponse: return "The camera sent a response the app didn't understand."
        }
    }
}

/// Reports download progress and hands back the finished file.
final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let onProgress: @Sendable (Double) -> Void
    var continuation: CheckedContinuation<URL, Error>?

    init(onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        // The system deletes `location` when this method returns, so move the file first.
        let keep = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try FileManager.default.moveItem(at: location, to: keep)
            continuation?.resume(returning: keep)
        } catch {
            continuation?.resume(throwing: error)
        }
        continuation = nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error, let continuation {
            continuation.resume(throwing: error)
            self.continuation = nil
        }
    }
}

/// Port of the Android NX Link logic: MobileLink handshake, UPnP ContentDirectory browse, file download.
/// Multicast discovery (SSDP) is skipped: the handshake already returns the device description URL,
/// and iOS multicast needs a special entitlement.
final class CameraClient {
    static let userAgent = "SEC_RVF_ML_Pixel"
    static let contentDirectory = "urn:schemas-upnp-org:service:ContentDirectory:1"

    private let session: URLSession
    private var callbackListener: NWListener?
    private var discoveredDescription: URL?

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = false      // keep camera traffic on Wi-Fi
        config.timeoutIntervalForRequest = 20
        session = URLSession(configuration: config)
    }

    // MARK: - Public

    func listPhotos() async throws -> [NXPhoto] {
        guard let me = localWiFiAddress() else { throw CameraError.noWiFiAddress }
        let camera = me.split(separator: ".").dropLast().joined(separator: ".") + ".1"

        log("listPhotos: iPhone \(me), camera \(camera)")
        discoveredDescription = nil
        startCallbackServer()
        let description = try await handshake(camera: camera, me: me)
        log("handshake OK, description: \(description)")
        // Every camera request needs the Android app's User-Agent, or the camera returns nothing.
        var descRequest = URLRequest(url: description)
        descRequest.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        let (xmlData, _) = try await session.data(for: descRequest)
        let xml = String(decoding: xmlData, as: UTF8.self)
        log("description is \(xmlData.count) bytes")
        log("description XML: \(Self.oneLine(xml, limit: 2000))")

        guard let control = controlURL(in: xml, base: description) else {
            log("no ContentDirectory controlURL in description")
            throw CameraError.noPhotoService
        }
        log("browsing \(control)")
        let photos = try await browse(control: control, objectID: "0")
        log("browse finished: \(photos.count) items")
        return photos
    }

    func saveToPhotos(_ photo: NXPhoto, onProgress: @escaping @Sendable (Double) -> Void) async throws {
        log("download start: \(photo.fullURL)")
        // The camera expects the same User-Agent the Android app sends on downloads.
        var request = URLRequest(url: photo.fullURL)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        do {
            let tmp = try await downloadWithProgress(request, onProgress: onProgress)
            log("download finished")
            try await finishSave(tmp: tmp, photo: photo)
        } catch {
            log("save failed: \(error)")
            throw error
        }
    }

    private func finishSave(tmp: URL, photo: NXPhoto) async throws {
        let ext = photo.isVideo ? "mp4" : "jpg"
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + ext)
        try FileManager.default.moveItem(at: tmp, to: dest)
        defer { try? FileManager.default.removeItem(at: dest) }

        try await PHPhotoLibrary.shared().performChanges {
            if photo.isVideo {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: dest)
            } else {
                PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: dest)
            }
        }
    }

    // MARK: - Download with progress

    /// Downloads one file and reports the fraction received (0 to 1) as it arrives.
    private func downloadWithProgress(_ request: URLRequest,
                                      onProgress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let delegate = DownloadProgressDelegate(onProgress: onProgress)
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = false
        config.timeoutIntervalForRequest = 20
        let downloadSession = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { downloadSession.finishTasksAndInvalidate() }
        return try await withCheckedThrowingContinuation { continuation in
            delegate.continuation = continuation
            downloadSession.downloadTask(with: request).resume()
        }
    }

    // MARK: - Logging

    /// Prints to the Xcode console with a [NX] prefix.
    func log(_ message: String) {
        print("[NX] \(message)")
    }

    /// Makes text printable on one line, showing \r and \n as escapes.
    static func oneLine(_ text: String, limit: Int) -> String {
        String(text.prefix(limit))
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    // MARK: - Callback server (port 7789)

    /// The camera sends event callbacks to http://<iPhone>:7789/eventCallback, as the
    /// Android app's ServerSocket(7789) does. Each request gets a plain "200 OK".
    /// Without this listener the camera drops the link right after the gallery appears.
    func startCallbackServer() {
        guard callbackListener == nil else { return }
        do {
            let listener = try NWListener(using: .tcp, on: 7789)
            listener.newConnectionHandler = { [weak self] conn in
                print("[NX] callback: camera connected on 7789")
                conn.start(queue: .global())
                self?.answerCallback(on: conn, buffer: Data())
            }
            listener.stateUpdateHandler = { state in
                print("[NX] callback listener state: \(state)")
            }
            listener.start(queue: .global())
            callbackListener = listener
        } catch {
            print("[NX] callback listener could not start: \(error)")
        }
    }

    private func answerCallback(on conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            var buf = buffer
            if let data { buf.append(data) }

            // Keep reading until the headers and any Content-Length body have arrived.
            let text = String(decoding: buf, as: UTF8.self)
            if let head = text.range(of: "\r\n\r\n") {
                let length = text.range(of: #"(?i)Content-Length:\s*(\d+)"#, options: .regularExpression)
                    .flatMap { Int(text[$0].split(separator: ":").last?.trimmingCharacters(in: .whitespaces) ?? "") } ?? 0
                let bodyBytes = buf.count - text[..<head.upperBound].utf8.count
                if bodyBytes >= length { self?.reply(on: conn, request: text); return }
            }
            if isComplete || error != nil {
                print("[NX] callback: connection ended early, error: \(String(describing: error))")
                self?.reply(on: conn, request: text)
                return
            }
            self?.answerCallback(on: conn, buffer: buf)
        }
    }

    private func reply(on conn: NWConnection, request: String) {
        // The camera's NOTIFY carries <DescriptionURL>http://...</DescriptionURL>.
        if let range = request.range(of: #"<DescriptionURL>\s*http://[^<\s]+\s*</DescriptionURL>"#,
                                     options: .regularExpression) {
            let value = String(request[range])
                .replacingOccurrences(of: "<DescriptionURL>", with: "")
                .replacingOccurrences(of: "</DescriptionURL>", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let url = URL(string: value) {
                discoveredDescription = url
                print("[NX] callback carried description URL: \(url)")
            }
        }
        let firstLine = request.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? "(empty)"
        print("[NX] callback request: \(firstLine) (\(request.utf8.count) bytes)")
        print("[NX] callback text: \(Self.oneLine(request, limit: 600))")
        let response = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        print("[NX] callback answered 200 OK")
        conn.send(content: Data(response.utf8), completion: .contentProcessed { _ in conn.cancel() })
    }

    // MARK: - Network identity

    /// The iPhone's IPv4 address on Wi-Fi (en0).
    func localWiFiAddress() -> String? {
        var result: String?
        var ptr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ptr) == 0, let first = ptr else { return nil }
        defer { freeifaddrs(ptr) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = p.pointee
            guard let addr = ifa.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET),
                  String(cString: ifa.ifa_name) == "en0" else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                        nil, 0, NI_NUMERICHOST)
            result = String(cString: host)
        }
        return result
    }

    // MARK: - MobileLink handshake

    /// Sends the same HEAD /mode/control request the Android app sends and reads back
    /// the URL of the camera's UPnP device description.
    private func handshake(camera: String, me: String) async throws -> URL {
        for port in 7788...7791 {
            if let found = discoveredDescription {
                log("using description URL from the camera's callback")
                return found
            }
            do {
                let url = try await handshake(host: camera, port: UInt16(port), me: me)
                log("port \(port): got description URL")
                return url
            } catch {
                log("port \(port) failed: \(error)")
            }
        }
        // Give the camera's callback a few seconds to carry the description URL.
        for _ in 0..<20 {
            if let found = discoveredDescription {
                log("using description URL from the camera's callback")
                return found
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        throw CameraError.handshakeFailed
    }

    private func handshake(host: String, port: UInt16, me: String) async throws -> URL {
        let lines = [
            "HEAD /mode/control HTTP/1.1",
            "User-Agent: SEC_MODE_PIXEL",
            "Connection: Close",
            "NTS : alive",
            "Content-Length: 0",
            "HOST-Mac : 02:00:00:00:00:00",
            "HOST-Address : \(me)",
            "HOST-port : \(port)",
            "HOST-PNumber : none",
            "Access-Method : manual",
            "CALLBACK: <http://\(me):7789/eventCallback>",
        ]
        let request = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)

        log("connecting to camera \(host):\(port)")
        let queue = DispatchQueue(label: "nxlink.handshake")
        let conn = NWConnection(host: NWEndpoint.Host(host),
                                port: NWEndpoint.Port(rawValue: port)!,
                                using: .tcp)
        defer { conn.cancel() }
        queue.asyncAfter(deadline: .now() + 8) { conn.cancel() }   // give up after 8 seconds

        try await waitReady(conn, queue: queue)
        try await send(request, on: conn)
        let reply = try await readUntilClosed(conn)

        let text = String(decoding: reply, as: UTF8.self)
        log("port \(port) reply (\(reply.count) bytes): \(Self.oneLine(text, limit: 600))")
        guard let range = text.range(of: #"http://[^\s<>"]+\.xml"#, options: .regularExpression),
              let url = URL(string: String(text[range])) else {
            throw CameraError.badResponse
        }
        return url
    }

    private func waitReady(_ conn: NWConnection, queue: DispatchQueue) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            var finished = false
            conn.stateUpdateHandler = { state in
                print("[NX] connection state: \(state)")
                guard !finished else { return }
                switch state {
                case .ready:
                    finished = true; cont.resume()
                case .failed(let error):
                    finished = true; cont.resume(throwing: error)
                case .cancelled:
                    finished = true; cont.resume(throwing: CameraError.handshakeFailed)
                default:
                    break
                }
            }
            conn.start(queue: queue)
        }
    }

    private func send(_ data: Data, on conn: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    private func readUntilClosed(_ conn: NWConnection) async throws -> Data {
        var buffer = Data()
        while true {
            let (chunk, isComplete) = try await receiveChunk(conn)
            buffer.append(chunk)
            if isComplete || buffer.count > 65_536 { return buffer }
        }
    }

    private func receiveChunk(_ conn: NWConnection) async throws -> (Data, Bool) {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Data, Bool), Error>) in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, isComplete, error in
                if let error { cont.resume(throwing: error); return }
                cont.resume(returning: (data ?? Data(), isComplete))
            }
        }
    }

    // MARK: - UPnP ContentDirectory

    private func controlURL(in xml: String, base: URL) -> URL? {
        let pattern = #"ContentDirectory:1</serviceType>[\s\S]*?<controlURL>([^<]+)</controlURL>"#
        guard let range = xml.range(of: pattern, options: .regularExpression) else { return nil }
        let match = String(xml[range])
        guard let path = match.range(of: #"(?<=<controlURL>)[^<]+"#, options: .regularExpression)
            .map({ String(match[$0]) }) else { return nil }
        return URL(string: path, relativeTo: base)?.absoluteURL
    }

    private func browse(control: URL, objectID: String) async throws -> [NXPhoto] {
        var photos: [NXPhoto] = []
        var start = 0
        var total = 0
        repeat {
            let body = """
            <?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" \
            s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>\
            <u:Browse xmlns:u="\(Self.contentDirectory)"><ObjectID>\(objectID)</ObjectID>\
            <BrowseFlag>BrowseDirectChildren</BrowseFlag><Filter>*</Filter>\
            <StartingIndex>\(start)</StartingIndex><RequestedCount>50</RequestedCount>\
            <SortCriteria></SortCriteria></u:Browse></s:Body></s:Envelope>
            """
            var request = URLRequest(url: control)
            request.httpMethod = "POST"
            request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
            request.setValue("\"\(Self.contentDirectory)#Browse\"", forHTTPHeaderField: "SOAPACTION")
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            request.httpBody = Data(body.utf8)

            let (data, _) = try await session.data(for: request)
            let reply = String(decoding: data, as: UTF8.self)

            let returned = Int(value(of: "NumberReturned", in: reply) ?? "0") ?? 0
            total = Int(value(of: "TotalMatches", in: reply) ?? "0") ?? 0
            guard let resultXML = value(of: "Result", in: reply).map(unescape) else {
                throw CameraError.badResponse
            }

            let parsed = DIDLParser.parse(resultXML)
            for folder in parsed.containers {
                photos += try await browse(control: control, objectID: folder)
            }
            photos += parsed.items
            start += returned
            if returned == 0 { break }
        } while start < total
        return photos
    }

    private func value(of tag: String, in xml: String) -> String? {
        guard let open = xml.range(of: "<\(tag)>"),
              let close = xml.range(of: "</\(tag)>", range: open.upperBound..<xml.endIndex) else { return nil }
        return String(xml[open.upperBound..<close.lowerBound])
    }

    private func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}

/// Parses the DIDL-Lite XML the camera returns inside a Browse reply.
final class DIDLParser: NSObject, XMLParserDelegate {
    private(set) var items: [NXPhoto] = []
    private(set) var containers: [String] = []

    private struct Res { let url: String; let size: Int64; let protocolInfo: String }
    private var resList: [Res] = []
    private var inItem = false
    private var title = ""
    private var date = ""
    private var currentText = ""
    private var currentRes: (size: Int64, proto: String)?

    static func parse(_ xml: String) -> DIDLParser {
        let parser = DIDLParser()
        let xmlParser = XMLParser(data: Data(xml.utf8))
        xmlParser.delegate = parser
        xmlParser.parse()
        return parser
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes attributeDict: [String: String] = [:]) {
        currentText = ""
        switch name {
        case "container":
            if let id = attributeDict["id"] { containers.append(id) }
        case "item":
            inItem = true; resList = []; title = ""; date = ""
        case "res":
            currentRes = (Int64(attributeDict["size"] ?? "") ?? 0, attributeDict["protocolInfo"] ?? "")
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?,
                qualifiedName: String?) {
        let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "dc:title": if inItem { title = text }
        case "dc:date": if inItem { date = String(text.prefix(10)) }
        case "res":
            if let cur = currentRes, let url = URL(string: text), !text.isEmpty {
                resList.append(Res(url: text, size: cur.size, protocolInfo: cur.proto))
            }
            currentRes = nil
        case "item":
            inItem = false
            guard let full = resList.max(by: { $0.size < $1.size }),
                  let fullURL = URL(string: full.url) else { return }
            let isVideo = full.protocolInfo.contains("video/")
            let thumb = resList.first { $0.protocolInfo.contains("_TN") }?.url
            items.append(NXPhoto(name: title,
                                 fullURL: fullURL,
                                 thumbURL: URL(string: thumb ?? (isVideo ? "" : full.url)),
                                 isVideo: isVideo,
                                 date: date))
        default: break
        }
    }
}
