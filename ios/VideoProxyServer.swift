import Foundation
import Network

/// A delegate protocol for managing the lifecycle of child connections.
protocol ProxyConnectionDelegate: AnyObject {
    
    /// Notifies the delegate that a connection handler has completed its work and can be released.
    ///
    /// - Parameter id: The unique identifier of the connection handler.
    func connectionDidClose(id: String)
}

/// A TCP-based video proxy server built using Apple’s Network framework.
///
/// `VideoProxyServer` is responsible for:
/// - Creating and managing a TCP listener
/// - Accepting incoming client connections
/// - Managing the lifecycle of active connection handlers
/// - Coordinating access to shared state in a thread-safe manner
///
/// The server is designed to be idempotent, thread-safe, and resilient to listener failures.
internal final class VideoProxyServer: ProxyConnectionDelegate {
    
    /// The underlying TCP listener.
    private var listener: NWListener?
    
    /// Disk-backed storage used for caching video data.
    private let storage: VideoCacheStorage
    
    /// The local port on which the server listens for incoming connections.
    internal let port: Int
    
    /// A thread-safe registry of active client connection handlers.
    private var activeHandlers: [String: ClientConnectionHandler] = [:]
    
    /// Internal cached running state used to prevent data races.
    private var _isRunning: Bool = false
    
    /// A mutual exclusion lock used to protect all shared mutable state.
    private let serverLock = NSLock()

    /// If true, only the first few segments of each video are cached.
    private var headOnlyCache: Bool

    // Internal constant: How many segments to cache when headOnlyCache is true.
    private let HEAD_SEGMENT_LIMIT = 3
    
    /// Indicates whether the server is currently running.
    ///
    /// This property is thread-safe and reflects the authoritative server state.
    var isRunning: Bool {
        serverLock.lock()
        defer { serverLock.unlock() }
        return _isRunning
    }
    
    /// Creates a new video proxy server.
    ///
    /// - Parameters:
    ///   - port: The local TCP port to bind the listener to.
    ///   - maxCacheSize: The maximum allowed size of the disk cache, in bytes.
    ///   - headOnlyCache: If true, only the first few segments of each video are cached.
    ///   - cacheDirectory: Overrides the cache location. Used by tests for isolation.
    init(port: Int, maxCacheSize: Int, headOnlyCache: Bool = false, cacheDirectory: URL? = nil) {
        self.port = port
        self.storage = VideoCacheStorage(maxCacheSize: maxCacheSize, directory: cacheDirectory)
        self.headOnlyCache = headOnlyCache
    }
    
    /// The start of every request the proxy accepts, up to the remote URL.
    ///
    /// Any app on the device can connect to the proxy, which fetches with this app's cookies. The
    /// random token, new for each launch, keeps it to URLs this library handed out.
    static let requestPrefix = "/proxy/\(UUID().uuidString.lowercased())?url="
    
    /// The local URL through which `url` is cached, or `nil` if it can't be encoded.
    static func proxyUrl(for url: String, port: Int) -> String? {
        // `&` is legal in a query, but here it would end the `url` parameter.
        let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&"))
        guard let encoded = url.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return "http://127.0.0.1:\(port)\(requestPrefix)\(encoded)"
    }
    
    /// Changes the cache settings without interrupting playback.
    func configure(maxCacheSize: Int, headOnlyCache: Bool) {
        serverLock.lock()
        self.headOnlyCache = headOnlyCache
        serverLock.unlock()
        storage.setMaxCacheSize(maxCacheSize)
    }
    
    /// Starts the TCP server, returning once it is accepting connections.
    ///
    /// This method is thread-safe and prevents duplicate startup attempts.
    ///
    /// - Throws: An error if the port is invalid or can't be bound, for example because it is in use.
    func start() throws {
        // A stopped listener takes a moment to release its port, for example after a JavaScript reload.
        let deadline = Date().addingTimeInterval(1)
        while true {
            do {
                return try bind()
            } catch NWError.posix(.EADDRINUSE) where Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
    }
    
    private func bind() throws {
        guard let rawPort = UInt16(exactly: port), rawPort > 0, let localPort = NWEndpoint.Port(rawValue: rawPort) else {
            throw Self.error("Invalid port: \(port)")
        }
        
        serverLock.lock()
        guard listener == nil else {
            serverLock.unlock()
            return
        }
        
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.serviceClass = .responsiveData
        // Only this device may connect; otherwise anyone on the same network could use the proxy.
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: localPort)
        
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            serverLock.unlock()
            throw error
        }
        self.listener = listener
        serverLock.unlock()
        
        let started = DispatchSemaphore(value: 0)
        var startError: Error?
        
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self = self, let listener = listener else { return }
            switch state {
            case .ready:
                self.serverLock.lock()
                if self.listener === listener { self._isRunning = true }
                self.serverLock.unlock()
                started.signal()
            case .waiting(let error), .failed(let error):
                startError = error
                started.signal()
                DispatchQueue.global().async { self.stop(listener) }
            default:
                break
            }
        }
        
        listener.newConnectionHandler = { [weak self] connection in
            self?.handleNewConnection(connection)
        }
        
        storage.removeAbandonedDownloads()
        listener.start(queue: DispatchQueue(label: "com.videocache.listener", qos: .userInitiated))
        
        let result = started.wait(timeout: .now() + 5)
        guard result == .success, startError == nil else {
            stop(listener)
            throw result == .success ? startError! : Self.error("Timed out binding port \(port)")
        }
        
        DispatchQueue.global(qos: .background).asyncAfter(deadline: .now() + 5.0) { [weak self] in
            self?.storage.prune()
        }
    }
    
    private static func error(_ message: String) -> NSError {
        NSError(domain: "VideoProxyServer", code: 500, userInfo: [NSLocalizedDescriptionKey: message])
    }
    
    /// Stops the server if `failed` is still its listener.
    private func stop(_ failed: NWListener) {
        serverLock.lock()
        let isCurrent = listener === failed
        serverLock.unlock()
        if isCurrent { stop() }
    }
    
    /// Stops the server and terminates all active client connections.
    ///
    /// This method is fully idempotent and safe to call multiple times.
    func stop() {
        serverLock.lock()
        
        guard _isRunning || listener != nil else {
            serverLock.unlock()
            return
        }
        
        _isRunning = false
        listener?.cancel()
        listener = nil
        
        let handlersToStop = activeHandlers.values
        activeHandlers.removeAll()
        
        serverLock.unlock()
        
        handlersToStop.forEach { $0.stop() }
    }
    
    /// Handles a newly accepted network connection.
    ///
    /// - Parameter connection: The incoming TCP connection.
    private func handleNewConnection(_ connection: NWConnection) {
        serverLock.lock()
        let limit = headOnlyCache ? HEAD_SEGMENT_LIMIT : 0
        serverLock.unlock()

        let handler = ClientConnectionHandler(
            connection: connection,
            storage: storage,
            port: port,
            initialSegmentsToCache: limit
        )
        
        handler.delegate = self
        
        var shouldStart = false
        
        serverLock.lock()
        if _isRunning {
            activeHandlers[handler.id] = handler
            shouldStart = true
        }
        serverLock.unlock()
        
        if shouldStart {
            handler.start()
        } else {
            connection.cancel()
        }
    }
    
    /// Removes a completed connection handler from the active registry.
    ///
    /// - Parameter id: The unique identifier of the closed connection.
    func connectionDidClose(id: String) {
        serverLock.lock()
        defer { serverLock.unlock() }
        activeHandlers.removeValue(forKey: id)
    }
    
    /// Clears all cached video data from persistent storage.
    func clearCache() {
        storage.clearAll()
    }
}