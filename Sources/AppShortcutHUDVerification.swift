import AppKit
import simd

/// Run explicitly with --ui-test --app-shortcut-smoke-test. LaunchServices is
/// injected: this harness never launches a target app or changes real shortcuts.
enum AppShortcutHUDVerification {
    static func run(overlay: OverlayController) {
        var assertions = 0
        func check(_ value: Bool, _ message: String) {
            assertions += 1
            if !value {
                fputs("FAIL: App shortcut assertion \(assertions): \(message); phase=\(overlay.systemPhase.rawValue) module=\(overlay.systemSelectedModule?.rawValue ?? "nil") targets=\(overlay.appNavigationTargetsForVerification.map { $0.identifier })\n", stderr)
                fflush(stderr)
                preconditionFailure(message)
            }
        }
        func later(_ delay: TimeInterval, _ action: @escaping () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
        }
        func verifyMapButtonCutouts() {
            guard let source = overlay.systemSourceWatchForVerification,
                  let frame = source.currentFrameForVerification,
                  let camera = source.currentCameraForVerification else {
                check(false, "Map cutout routing requires the live source frame"); return
            }
            let original = source.desktopMapOcclusionEnabled
            defer { source.desktopMapOcclusionEnabled = original }
            source.desktopMapOcclusionEnabled = false
            let targets: [HUDNavigationTarget] = [.module(.storage), .module(.activityMonitor)]
            var samples: [(point: CGPoint, target: HUDNavigationTarget)] = []
            for hit in frame.hits {
                let center = hit.rect.origin + hit.rect.size * 0.5
                guard let projected = camera.camera.project(SIMD3(center.x, center.y, 0), world: hit.world, viewport: source.bounds)?.point,
                      let target = source.navigationTarget(at: projected), targets.contains(target) else { continue }
                for y in 1...9 { for x in 1...9 {
                    let p = hit.rect.origin + hit.rect.size * SIMD2(Double(x) / 10, Double(y) / 10)
                    guard let point = camera.camera.project(SIMD3(p.x, p.y, 0), world: hit.world, viewport: source.bounds)?.point,
                          source.navigationTarget(at: point) == target else { continue }
                    samples.append((point, target))
                } }
            }
            source.desktopMapOcclusionEnabled = true
            for target in targets {
                let visible = samples.filter { $0.target == target && source.bottomButtonContains($0.point) }
                let cutouts = samples.filter { $0.target == target && !source.bottomButtonContains($0.point) }
                check(!visible.isEmpty && !cutouts.isEmpty,
                      "Both bottom plates have sampled visible faces and transparent parts inside their original raycast quads")
                check(visible.allSatisfy { source.navigationTarget(at: $0.point) == target },
                      "Map clipping preserves navigation on each visible bottom plate")
                check(cutouts.allSatisfy { source.navigationTarget(at: $0.point) == nil },
                      "Transparent bottom-card cutouts leave the centre beneath them (Map clicks and pins, Personal ID's art) to the module")
            }
            source.desktopMapOcclusionEnabled = false
            check(samples.allSatisfy { source.navigationTarget(at: $0.point) == $0.target },
                  "Without a map or Personal ID's art beneath them, the bottom buttons keep their authored hit regions")
        }
        func verifyDesktopPresentations() {
            guard let source = overlay.systemSourceWatchForVerification else {
                check(false, "Shortcut artwork requires the existing live source shell"); return
            }
            let original = source.desktopNavigationForVerification, language = L10n.language
            defer {
                L10n.language = language
                source.setDesktopNavigation(original)
                source.refreshDesktopLanguage()
            }
            let bitmap = CGContext(data: nil, width: 12, height: 8, bitsPerComponent: 8,
                bytesPerRow: 48, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            bitmap.setFillColor(NSColor.systemRed.cgColor); bitmap.fill(CGRect(x: 2, y: 1, width: 8, height: 6))
            let originalIcon = NSImage(cgImage: bitmap.makeImage()!, size: CGSize(width: 12, height: 8))
            // The user's two-app example is the first nine-row pool overflow.
            // Keep these presentations in memory; never save/launch fixture apps.
            let pair = ["Codex", "WeChat"].map {
                HUDAppShortcutPresentation(id: UUID(), name: $0, iconPreset: .original, icon: originalIcon)
            }
            for count in [0, 1, 2, 3] {
                let fixtures = count <= 2 ? Array(pair.prefix(count)) : pair + [
                    HUDAppShortcutPresentation(id: UUID(), name: "Third app", iconPreset: .original, icon: originalIcon)]
                source.setDesktopNavigation(HUDDesktopWatchNavigation.entries(shortcuts: fixtures))
                for _ in 0..<200 { if !source.scrollDesktopNavigation(1) { break } }
                check(source.desktopPointForVerification(target: .module(.addApp)) != nil,
                      "Add App remains reachable after zero, one, two or three custom shortcuts")
                check(fixtures.allSatisfy { source.desktopPointForVerification(target: .appShortcut($0.id)) != nil },
                      "Every trailing custom app has a visible, correctly clipped hit region")
                if let frame = source.currentFrameForVerification, let camera = source.currentCameraForVerification,
                   let scroll = frame.layoutReport.scroll, let viewport = frame.node(scroll.viewportID), let rect = viewport.rect {
                    let rightIDs = Set(frame.hits.filter {
                        frame.node($0.buttonID)?.node.path.contains("/RightBottomNode/") == true
                    }.map(\.buttonID))
                    check(!rightIDs.isEmpty && frame.hits.filter { rightIDs.contains($0.buttonID) }.allSatisfy { !$0.masks.isEmpty },
                          "Recycled faces retain the viewport mask for draw and input")
                    for edge in [rect.origin.y - 3, rect.origin.y + rect.size.y + 3] {
                        for column in 1..<10 {
                            let local = SIMD3(rect.origin.x + rect.size.x * Double(column) / 10, edge, 0)
                            if let point = camera.camera.project(local, world: camera.worldRoot * viewport.worldMatrix,
                                                                 viewport: source.bounds)?.point {
                                let hit = frame.button(at: point, camera: camera.camera, viewport: source.bounds)
                                check(hit.map { !rightIDs.contains($0) } ?? true,
                                      "No shortcut accepts clicks beyond either projected scroll edge")
                            }
                        }
                    }
                } else { check(false, "Shortcut edge checks require the actual source viewport") }
                do {
                    check(try source.verifyCurrentAccessibilityGeometryForVerification() > 0,
                          "Odd and overflowing rows expose their current clipped accessibility geometry")
                    if count == 2, let output = ProcessInfo.processInfo.environment["HUD_APP_SHORTCUT_PREVIEW_DIR"],
                       let view = source.window?.contentView as? SystemHUDView {
                        let directory = URL(fileURLWithPath: output, isDirectory: true)
                        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                        try view.writePNG(to: directory.appendingPathComponent("two-shortcuts-bottom.png"), scale: 1,
                                          background: NSColor(white: 0.08, alpha: 1).cgColor)
                    }
                } catch { check(false, "Shortcut layout/preview: \(error)") }
            }
            let shortcuts = AppShortcutIcon.allCases.enumerated().map { index, preset in
                HUDAppShortcutPresentation(id: UUID(), name: index == 1 ? "微信 WeChat" : "Saved application \(index)",
                    iconPreset: preset, icon: originalIcon)
            }
            source.setDesktopNavigation(HUDDesktopWatchNavigation.entries(shortcuts: shortcuts))
            func reveal(_ target: HUDNavigationTarget) {
                for _ in 0..<100 { if !source.scrollDesktopNavigation(-1) { break } }
                for _ in 0..<100 {
                    if source.desktopPointForVerification(target: target) != nil
                        && source.desktopPresentationForVerification(target: target)?.captionVisible == true { return }
                    if !source.scrollDesktopNavigation(1) { break }
                }
                check(false, "Every recycled shortcut must show its saved name when reached: \(target.identifier)")
            }
            for shortcut in shortcuts {
                let target = HUDNavigationTarget.appShortcut(shortcut.id)
                reveal(target)
                do {
                    check(try source.verifyCurrentAccessibilityGeometryForVerification() > 0,
                          "Queried accessibility geometry matches every recycled shortcut after scrolling")
                } catch { check(false, "Accessibility projection after scrolling: \(error)") }
                guard let shown = source.desktopPresentationForVerification(target: target) else {
                    check(false, "A reached shortcut must have rendered artwork and a caption"); continue
                }
                check(shown.caption == shortcut.name && shown.captionVisible && !shown.wrapped,
                      "Recycled plates keep the complete, single-line saved app name, including previously hidden BackPack text")
                let chosen = AppShortcutArtwork.image(for: shortcut.iconPreset, original: originalIcon,
                    size: 96, color: NSColor(white: 0.12, alpha: 1)).map(HUDSourceDesktopIconLayout.image)
                check((shown.image != nil) == (chosen != nil) && shown.vectorVisible == (chosen == nil),
                      "The displayed app uses its chosen game/original raster or shared vector fallback")
                if let chosen, let image = shown.image {
                    check(image.width == chosen.width && image.height == chosen.height
                        && CFEqual(image.dataProvider!.data!, chosen.dataProvider!.data!),
                          "Displayed shortcut pixels match the selected artwork, including original app colors")
                }
            }
            source.isHidden = true
            check(source.desktopAccessibilityAvailabilityForVerification.allSatisfy { $0.hidden && !$0.enabled },
                  "Hiding the source shell immediately hides and disables all accessibility buttons")
            source.isHidden = false
            do {
                check(try source.verifyCurrentAccessibilityGeometryForVerification() > 0,
                      "Showing the source shell restores current accessibility geometry without another frame")
            } catch { check(false, "Accessibility projection after visibility change: \(error)") }
            let selected = source.selectedDesktopModule
            for language in [AppLanguage.english, .simplifiedChinese, .traditionalChinese, .japanese, .korean] {
                L10n.language = language
                source.refreshDesktopLanguage()
                check(source.desktopPresentationForVerification(target: .module(.system))?.caption == HUDModule.system.title
                    && source.desktopPresentationForVerification(target: .module(.about))?.caption == HUDModule.about.title,
                      "Language changes update visible navigation captions without recreating the HUD")
                check(source.desktopAccessibilityLabelsForVerification.contains(HUDModule.profile.title)
                    && source.desktopAccessibilityLabelsForVerification.contains(L10n.text("Quit EndfieldHUD", "退出 EndfieldHUD"))
                    && source.desktopProfileCaptionsForVerification.contains(UserProfile.defaultAuthorityCaption),
                      "Profile text and accessibility action labels follow the new language immediately")
                reveal(.module(.fileShelf))
                let shelf = source.desktopPresentationForVerification(target: .module(.fileShelf))
                check(shelf?.wrapped == !L10n.isChinese,
                      "Japanese and Korean shelf titles wrap while Chinese keeps its compact single line")
                if language == .japanese || language == .korean, let shelf {
                    check(shelf.fontSize >= 20 && shelf.captionSize.width >= 124 && shelf.captionSize.height >= 56,
                          "The live source shelf caption keeps a readable font and a two-line area after language changes")
                    if language == .japanese {
                        check(shelf.caption == "一時ファイル\nシェルフ",
                              "Japanese uses two natural caption lines instead of shrinking the complete name")
                    }
                }
                reveal(.appShortcut(shortcuts[1].id))
                check(source.desktopPresentationForVerification(target: .appShortcut(shortcuts[1].id))?.caption == shortcuts[1].name
                    && source.selectedDesktopModule == selected,
                      "Language refresh preserves custom names and the selected module")
            }
        }
        func clickSource(_ target: HUDNavigationTarget) {
            guard let source = overlay.systemSourceWatchForVerification, let window = source.window else {
                check(false, "A source navigation click requires the live scene and its shared window")
                return
            }
            // Exercise the same bounded scroll action exposed to accessibility,
            // then the real projected mouse-down/up path. Never post global input.
            for _ in 0..<100 { if !source.scrollDesktopNavigation(-1) { break } }
            var point = source.desktopPointForVerification(target: target)
            for _ in 0..<100 {
                if point != nil || !source.scrollDesktopNavigation(1) { break }
                point = source.desktopPointForVerification(target: target)
            }
            guard let point else {
                check(false, "The saved desktop action must be reachable through projected source navigation: \(target.identifier)")
                return
            }
            check(source.navigationTarget(at: point) == target,
                  "The displayed source button raycast resolves the requested desktop identity")
            let location = source.convert(point, to: nil)
            for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) else {
                    check(false, "The local source click fixture must create a mouse event")
                    return
                }
                if type == .leftMouseDown { source.mouseDown(with: event) }
                else { source.mouseUp(with: event) }
            }
        }
        let target = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        let item: AppShortcut
        do { item = try overlay.addAppShortcutForVerification(target) }
        catch { preconditionFailure("App shortcut fixture: \(error)") }
        var launches = 0
        var observedCompletion: ((Result<NSRunningApplication, Error>) -> Void)?
        overlay.launchAppShortcut = { url, completion in
            launches += 1
            check(overlay.systemPhase == .closed && overlay.systemShellIdentity == nil,
                  "Launch waits until the HUD has closed and released its presentation")
            check(overlay.lastClosedAnimationCount == 0, "Close animation is completely retired before launch")
            check(url == target, "The chosen app installation is passed through")
            observedCompletion = completion
        }
        // A folder shortcut goes to the folder opener only, never to the application launcher, and the
        // application above never reaches the folder opener. Nothing opens in Finder: the opener is a stand-in
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("EndfieldHUD-ShortcutFolder-\(UUID().uuidString)", isDirectory: true)
        var folderOpens = 0
        var folderCompletion: ((Result<Void, Error>) -> Void)?
        overlay.openFolderShortcut = { url, completion in
            folderOpens += 1
            check(overlay.systemPhase == .closed && overlay.systemShellIdentity == nil,
                  "A folder opens only after the HUD has closed and released its presentation")
            check(url.path == folder.resolvingSymlinksInPath().path, "The saved folder is passed through")
            folderCompletion = completion
        }
        func openedEvents() -> Int { overlay.eventLog.events.filter { $0.kind == .appShortcutOpened }.count }
        // Open on the folder's tile: the HUD closes, the folder opener gets it, the event log says Opened; a failed
        // open returns to Shortcuts with the error, as an application's does
        func verifyFolderShortcut(_ done: @escaping () -> Void) {
            // Saved last, so the application checks above still see their own tile as the last shortcut
            let folderItem: AppShortcut
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                folderItem = try overlay.addAppShortcutForVerification(folder)
            } catch { preconditionFailure("Folder shortcut fixture: \(error)") }
            let launchesBefore = launches, eventsBefore = openedEvents()
            _ = overlay.toggleSystemOverlay(snapshot: .unavailable, configuration: .defaults)
            later(SystemHUDView.entranceDuration + 0.3) {
                check(Array(overlay.appNavigationTargetsForVerification.suffix(2)) == [.appShortcut(folderItem.id), .module(.addApp)],
                      "The folder has its own right-hand tile, before the final Add App tile")
                overlay.activateAppNavigationForVerification(folderItem.id)
                later(SystemHUDView.exitDuration + 0.3) {
                    check(folderOpens == 1 && launches == launchesBefore && overlay.systemPhase == .closed,
                          "Open on a folder closes the HUD and hands the folder to the folder opener only")
                    folderCompletion?(.success(()))
                    check(openedEvents() == eventsBefore + 1, "An opened folder adds the Opened event")
                    _ = overlay.toggleSystemOverlay(snapshot: .unavailable, configuration: .defaults)
                    later(SystemHUDView.entranceDuration + 0.3) {
                        overlay.activateAppNavigationForVerification(folderItem.id)
                        later(SystemHUDView.exitDuration + 0.3) {
                            check(folderOpens == 2, "A second Open hands the folder over again")
                            folderCompletion?(.failure(AppShortcutStoreError.folderChanged))
                            later(SystemHUDView.entranceDuration + 0.3) {
                                check(overlay.systemPhase == .open && overlay.systemSelectedModule == .addApp
                                      && overlay.systemAppLaunchErrorForVerification == AppShortcutStoreError.folderChanged.localizedDescription,
                                      "A failed folder open returns to Shortcuts with the folder error")
                                overlay.forceCloseSystemOverlay()
                                try? FileManager.default.removeItem(at: folder)
                                done()
                            }
                        }
                    }
                }
            }
        }
        _ = overlay.toggleSystemOverlay(snapshot: .unavailable, configuration: .defaults)
        later(SystemHUDView.entranceDuration + 0.3) {
            verifyMapButtonCutouts()
            verifyDesktopPresentations()
            let shell = overlay.systemShellIdentity, host = overlay.systemCenterHostIdentity
            overlay.selectSystemModule(.addApp)
            later(HUDModuleContent.transitionDuration + 0.3) {
                check(overlay.systemSelectedModule == .addApp && overlay.systemShellIdentity == shell
                      && overlay.systemCenterHostIdentity == host, "Add App retains the shared shell and host")
                check(Array(overlay.appNavigationTargetsForVerification.suffix(2)) == [.appShortcut(item.id), .module(.addApp)],
                      "The saved application is a distinct right tile before the final Add App tile")
                clickSource(.module(.power))
                later(HUDModuleContent.transitionDuration + 0.3) {
                    check(overlay.systemSelectedModule == .power && overlay.systemPhase == .open
                          && !overlay.systemQuitConfirmationVisibleForVerification,
                          "The projected Power module opens the battery page instead of hijacking overview or quit")
                    overlay.selectSystemModule(.notes, animated: false)
                    clickSource(.appShortcut(item.id))
                    overlay.activateAppNavigationForVerification(item.id)
                    check(overlay.systemPhase == .closing && launches == 0, "Click begins closing without activating a target")
                    later(SystemHUDView.exitDuration + 0.3) {
                        check(launches == 1 && overlay.systemPhase == .closed, "Repeated click launches only once")
                        check(!overlay.toggleSystemOverlay(snapshot: .unavailable, configuration: .defaults),
                              "A pending OS launch cannot race a reopened HUD")
                        observedCompletion?(.success(NSRunningApplication.current))
                        check(overlay.eventLog.events.contains { $0.kind == .appShortcutOpened && $0.detail == item.name },
                              "Successful launch adds an app action event")
                        _ = overlay.toggleSystemOverlay(snapshot: .unavailable, configuration: .defaults)
                        later(SystemHUDView.entranceDuration + 0.3) {
                            check(overlay.systemSelectedModule == .notes, "Launching a navigation shortcut preserves the last content module")
                            overlay.activateAppNavigationForVerification(item.id)
                            overlay.forceCloseSystemOverlay()
                            later(SystemHUDView.exitDuration + 0.3) {
                                check(launches == 1 && overlay.systemPhase == .closed, "Forced close cancels an unlaunched request")
                                _ = overlay.toggleSystemOverlay(snapshot: .unavailable, configuration: .defaults)
                                later(SystemHUDView.entranceDuration + 0.3) {
                                    overlay.activateAppNavigationForVerification(item.id)
                                    later(SystemHUDView.exitDuration + 0.3) {
                                        check(launches == 2, "A later explicit launch is accepted")
                                        observedCompletion?(.failure(NSError(domain: "ShortcutFixture", code: 1,
                                            userInfo: [NSLocalizedDescriptionKey: "Test launch failure"])))
                                        later(SystemHUDView.entranceDuration + 0.3) {
                                            check(overlay.systemPhase == .open && overlay.systemSelectedModule == .addApp
                                                  && overlay.systemAppLaunchErrorForVerification == "Test launch failure",
                                                  "An OS launch failure returns to an editable shortcut with the error")
                                            overlay.activateAppNavigationForVerification(item.id)
                                            later(SystemHUDView.exitDuration + 0.3) {
                                                check(launches == 3, "Retry hands off after another complete close")
                                                overlay.forceCloseSystemOverlay()
                                                observedCompletion?(.failure(NSError(domain: "ShortcutFixture", code: 2)))
                                                check(overlay.systemPhase == .closed, "A stale launch callback cannot reopen after shutdown")
                                                check(folderOpens == 0, "Applications never reach the folder opener")
                                                verifyFolderShortcut {
                                                    print("PASS: \(assertions) app-shortcut HUD assertions; shared shell, close-first launch, duplicate-click gate, cancellation, errors and retry, folder shortcuts")
                                                    NSApp.terminate(nil)
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
