import Darwin

/// A private system framework loaded at run time. Symbols resolve by name, and
/// a missing framework or symbol gives nil, so the feature that needs it turns
/// itself off instead of crashing. Now Playing's MediaRemote and the rim's
/// DisplayServices load through it
struct HUDPrivateFramework {
    private let lookup: (String) -> UnsafeMutableRawPointer?

    /// Resolves names through `lookup` (a test hides a symbol by answering nil)
    init(lookup: @escaping (String) -> UnsafeMutableRawPointer?) {
        self.lookup = lookup
    }

    /// Opens the framework at `path` once; every symbol is then looked up in it
    init(path: String) {
        let handle = dlopen(path, RTLD_LAZY | RTLD_LOCAL)
        self.init(lookup: { name in handle.flatMap { dlsym($0, name) } })
    }

    func address(_ name: String) -> UnsafeMutableRawPointer? { lookup(name) }

    /// The function `name` as `type`, which must be its exact C prototype
    func symbol<T>(_ name: String, _ type: T.Type) -> T? {
        address(name).map { unsafeBitCast($0, to: type) }
    }
}
