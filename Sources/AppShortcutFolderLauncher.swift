import AppKit

/// A folder shortcut's Open, called like `launch` only after the HUD's closing
/// animation completes. The store resolved the bookmark without mounting or UI;
/// here the folder is checked again right before it opens, so a path that has
/// become a file, an application or another package is never opened or run.
/// Finder opens the folder in a window and comes to the front
extension AppShortcutLauncher {
    static func openFolder(url: URL, completion: @escaping (Result<Void, Error>) -> Void) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { openFolder(url: url, completion: completion) }
            return
        }
        let scoped = url.startAccessingSecurityScopedResource()
        let finish: (Result<Void, Error>) -> Void = { result in
            if scoped { url.stopAccessingSecurityScopedResource() }
            if Thread.isMainThread { completion(result) }
            else { DispatchQueue.main.async { completion(result) } }
        }
        do { _ = try AppShortcutStore.folderMetadata(at: url) }
        catch { finish(.failure(error)); return }
        let finder = "com.apple.finder"
        guard let finderURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: finder) else {
            finish(.failure(AppShortcutStoreError.folderUnavailable(L10n.text("macOS did not return an application", "macOS 未返回应用"))))
            return
        }
        // As the app launcher does: on macOS 14 the HUD hands activation to Finder
        if #available(macOS 14.0, *) { NSApp.yieldActivation(toApplicationWithBundleIdentifier: finder) }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: finderURL, configuration: configuration) { _, error in
            if let error { finish(.failure(error)) } else { finish(.success(())) }
        }
    }
}
