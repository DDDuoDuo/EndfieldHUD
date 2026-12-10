import AppKit
import ImageIO
import simd

/// Display > Volume on the rim and Brightness on the rim in the isolated app
/// (--ui-test --rim-smoke-test). A diagnostic run: the output is the audio
/// fixture and the HUD screen's brightness the fixture backend, so nothing
/// here changes the real volume or brightness. At af4924dc the rails take
/// no press and show no value, so every case fails there
enum RimHUDVerification {
    private static var session: Session?
    static func run(overlay: OverlayController) {
        precondition(CommandLine.arguments.contains("--ui-test"))
        let value = Session(overlay); session = value; value.start()
    }

    private final class Session {
        typealias Kind = HUDSourceRimMeters.Kind
        typealias Step = (@escaping () -> Void) -> Void
        /// The cut checks sample this many degrees of arc either side of the value
        static let cutSampleDegrees = 2.0
        /// Lit white over the faint track: at least this much brighter (0 to 255) and this many times as bright
        static let litMargin = 40.0, litRatio = 1.5
        /// A muted output's lit part reads at most this share of its unmuted brightness
        static let mutedShare = 0.8
        /// A press lands within this share of the projected value
        static let pressTolerance = 0.01
        /// Exported colours match their tokens within this much per channel (0 to 255)
        static let colourTolerance = 24.0
        /// Share of rail (6)'s length, from its lower end, sampled for the stretch the game leaves undrawn today
        static let undrawnShares = [0.05, 0.12, 0.2]

        let overlay: OverlayController
        var view: SystemHUDView!
        var count = 0, done = false
        var monitor: Any?
        /// The HUD's screen, the one the brightness meter follows
        var display: CGDirectDisplayID = 0
        /// Case 2's readings, which case 7 compares the switched-off rail with
        var litLevel = 0.0, stretchTrackLevel = 0.0

        init(_ overlay: OverlayController) { self.overlay = overlay }

        func start() {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .mouseEntered, .mouseExited, .cursorUpdate,
                .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp, .scrollWheel, .keyDown, .keyUp]) { _ in nil }
            centrePointer()
            var config = AppConfiguration.defaults; config.closeOnFocusLost = false; config.language = .english
            // No boot log: it holds the rim's presses while it plays
            config.bootLog = .off
            overlay.settingsController!.update { $0 = config }; overlay.initialModuleRequest = .eventLog
            check(overlay.toggleSystemOverlay(snapshot: .unavailable, configuration: config), "Isolated HUD opens")
            wait("open", until: { self.overlay.systemPhase == .open && self.overlay.systemSelectedModule == .eventLog }) { [self] in
                view = NSApp.windows.compactMap { $0.contentView as? SystemHUDView }.first!
                display = view.window?.screen.flatMap { HUDDisplayPolicy.displayID(for: $0) } ?? 0
                check(view.sourceWatchForVerification != nil && view.sourceFailureForVerification == nil, "The source shell renders")
                let steps: [Step] = [fixtureGuard, cutDrawn, pressAndDrag, bandAndWheel, whoWins, mute, switchOff, liveFollow,
                                     hover, gyro, voiceOver, profileSplit, export, lifecycle, sourceFailure]
                run(steps, from: 0)
            }
        }

        func run(_ steps: [Step], from index: Int) {
            guard index < steps.count else { return }
            let step = steps[index]
            step { [self] in run(steps, from: index + 1) }
        }

        // MARK: Cases

        /// 1 A diagnostic run reads and writes only the brightness fixture
        func fixtureGuard(_ next: @escaping () -> Void) {
            check(overlay.brightness.backendForVerification is HUDBrightnessFixtureBackend,
                  "A diagnostic run reads and writes the brightness fixture, never the screen")
            check(display != 0 && backend.reads == [display] && backend.liveRegistrations.count == 1,
                  "The open reads the HUD screen's brightness once and follows its change signal: \(backend.reads)")
            check(reading(.volume) == HUDSourceRimMeters.Reading(percent: 55, dimmed: false)
                  && reading(.brightness) == HUDSourceRimMeters.Reading(percent: 60, dimmed: false),
                  "Both meters show the fixtures' levels")
            next()
        }

        /// 2 The white is cut at the value over the faint track; rail (6)'s lower stretch, which the game leaves
        /// undrawn today, is drawn as part of the meter
        func cutDrawn(_ next: @escaping () -> Void) {
            overlay.audio.setOutputVolume(0.35)
            wait("volume 35 on the rim", until: { self.reading(.volume)?.percent == 35 }) { [self] in
                let image = frame()
                for (kind, percent) in [(Kind.volume, 35.0), (Kind.brightness, 60.0)] {
                    let pair = cutPair(image, kind, percent)
                    check(lit(pair.lit, over: pair.track),
                          "The \(kind) meter at \(percent) % is lit before the cut and track grey after it: \(pair.lit) / \(pair.track)")
                    if kind == .volume { litLevel = pair.lit }
                }
                for share in Self.undrawnShares {
                    let level = luminance(image, at: point(.volume, undrawnPercent(share)))
                    check(level > litLevel * 0.5,
                          "Rail (6)'s lower stretch is lit at volume 35 (its fill is the whole rail): \(level) against \(litLevel)")
                }
                overlay.audio.setOutputVolume(0.05)
                wait("volume 5 on the rim", until: { self.reading(.volume)?.percent == 5 }) { [self] in
                    let low = frame(), pair = cutPair(low, .volume, 5)
                    check(lit(pair.lit, over: pair.track),
                          "At volume 5 the stretch before the cut is lit and the one after it track grey: \(pair.lit) / \(pair.track)")
                    stretchTrackLevel = pair.track
                    next()
                }
            }
        }

        /// 3 A press jumps to the pressed point and a drag follows, past either end too; flat, with Level HUD
        /// on, and with parallax and perspective at 2
        func pressAndDrag(_ next: @escaping () -> Void) {
            let variants: [(String, (inout AppConfiguration) -> Void)] = [
                ("Flat", { _ in }),
                ("Level HUD", { $0.levelHUD = true }),
                ("Parallax and perspective at 2", { $0.levelHUD = false; $0.parallaxIntensity = 2; $0.perspectiveIntensity = 2 })
            ]
            func variant(_ index: Int) {
                guard index < variants.count else {
                    overlay.settingsController!.update { $0.parallaxIntensity = 1; $0.perspectiveIntensity = 1; $0.levelHUD = false }
                    settled(then: next)
                    return
                }
                overlay.settingsController!.update(variants[index].1)
                settled { [self] in
                    for kind in Kind.allCases { pressAndDragOn(kind, label: variants[index].0) }
                    variant(index + 1)
                }
            }
            variant(0)
        }

        func pressAndDragOn(_ kind: Kind, label: String) {
            let pressed = point(kind, 80)
            check(view.hitTest(view.convert(pressed, to: view.superview)) === view && view.rimMeterForVerification(at: pressed) == kind,
                  "\(label): the HUD takes a press on the \(kind) meter")
            deliver(.leftMouseDown, at: pressed)
            check(view.rimHeldForVerification == kind && abs(level(kind) - 0.8) <= Self.pressTolerance,
                  "\(label): a press at the projected 80 % point of the \(kind) meter sets 0.80: \(level(kind))")
            deliver(.leftMouseDragged, at: beyond(kind, end: 100))
            check(level(kind) == 1, "\(label): a drag past the \(kind) meter's full end sets 1.00: \(level(kind))")
            deliver(.leftMouseDragged, at: beyond(kind, end: 0))
            check(level(kind) == 0, "\(label): a drag past the \(kind) meter's 0 end sets 0.00: \(level(kind))")
            deliver(.leftMouseUp, at: beyond(kind, end: 0))
            check(view.rimHeldForVerification == nil, "\(label): the release ends the \(kind) gesture")
        }

        /// 4 Both ends and the middle of each meter take presses; a wheel there changes nothing, while a wheel
        /// over the list's empty gap on a meter still scrolls the list
        func bandAndWheel(_ next: @escaping () -> Void) {
            for kind in Kind.allCases {
                for percent in [2.0, 50.0, 98.0] {
                    let pressed = point(kind, percent)
                    check(view.rimMeterForVerification(at: pressed) == kind, "The \(kind) meter takes a press at \(percent) %")
                    deliver(.leftMouseDown, at: pressed)
                    check(view.rimHeldForVerification == kind && abs(level(kind) * 100 - percent) <= Self.pressTolerance * 100,
                          "A press at \(percent) % of the \(kind) meter sets it there: \(level(kind))")
                    deliver(.leftMouseUp, at: pressed)
                }
            }
            let volumeBefore = volume, writesBefore = backend.writes.count
            for kind in Kind.allCases { scroll(at: point(kind, 50)) }
            check(volume == volumeBefore && backend.writes.count == writesBefore && view.rimHeldForVerification == nil,
                  "A wheel on the rim changes neither the volume nor the brightness")
            let gaps = Kind.allCases.compactMap { kind in source.rimListGapPercentsForVerification(kind).first.map { (kind, Double($0)) } }
            guard source.desktopListScrollsForVerification, let gap = gaps.first else {
                print("rim: no list gap lies on a meter here, or the list has nothing to scroll; the wheel over a gap is a manual check")
                next(); return
            }
            let position = source.desktopListPositionForVerification
            scroll(at: point(gap.0, gap.1))
            later(0.4) { [self] in
                check(source.desktopListPositionForVerification != position,
                      "A wheel over the list's empty gap on the \(gap.0) meter still scrolls the list")
                // A list gesture drifting onto a meter needs phased trackpad events: the owner's manual check
                next()
            }
        }

        /// 5 Who wins a press: the list's tiles, the power bar, pinned notes, the Sanity gauge, open pop-ups and
        /// module switches keep theirs; the rim wins over the map's invisible disc area; a right press goes on as before
        func whoWins(_ next: @escaping () -> Void) {
            for kind in Kind.allCases {
                let covered = source.rimCoveredPercentsForVerification(kind)
                check(covered.allSatisfy { view.rimMeterForVerification(at: point(kind, Double($0))) == nil },
                      "The list's tiles, arrows and logo keep their presses on the \(kind) meter: \(covered)")
                let bar = view.chargeViewRectForVerification
                let underBar = stride(from: 0.0, through: 100, by: 1).filter { bar.contains(point(kind, $0)) }
                check(underBar.allSatisfy { view.rimMeterForVerification(at: point(kind, $0)) == nil },
                      "The power bar keeps its presses over the \(kind) meter: \(underBar)")
            }
            if let tile = source.desktopPointForVerification(target: .module(.notes)) {
                check(view.rimMeterForVerification(at: tile) == nil && view.hitTest(view.convert(tile, to: view.superview)) === source,
                      "A tile point goes to the tile")
            }
            let middle = point(.volume, 50)
            guard let note = try? view.installPinnedNoteForVerification(over: middle) else { fail("A pinned note lies over the volume meter") }
            let before = volume
            check(view.rimMeterForVerification(at: middle) == nil, "A pinned note over the meter takes the press")
            deliver(.leftMouseDown, at: middle); deliver(.leftMouseUp, at: middle)
            check(volume == before && view.rimHeldForVerification == nil, "A press on the pinned note leaves the volume as it was")
            view.performNoteActionForVerification("note:\(note.uuidString):pin")
            wait("note unpinned", until: { self.view.visibleNotesForVerification.isEmpty }) { [self] in
                placeSanity(over: Kind.allCases, index: 0) { [self] in
                    overlay.settingsController!.update { $0.overlayLayout.sanity = HUDOverlayLayout.Placement() }
                    whoWinsOverModules(next)
                }
            }
        }

        /// Moves the Sanity gauge over each meter's middle in turn: there the gauge keeps the press
        func placeSanity(over kinds: [Kind], index: Int, then next: @escaping () -> Void) {
            guard index < kinds.count else { next(); return }
            let kind = kinds[index], target = point(kind, 50)
            func attempt(_ round: Int) {
                let size = HUDAccountGauge.size
                let origin = view.accountGaugePointForVerification(.zero)
                let across = view.accountGaugePointForVerification(CGPoint(x: size.width, y: 0))
                let down = view.accountGaugePointForVerification(CGPoint(x: 0, y: size.height))
                let centre = view.accountGaugePointForVerification(CGPoint(x: size.width / 2, y: size.height / 2))
                let a = CGVector(dx: (across.x - origin.x) / size.width, dy: (across.y - origin.y) / size.width)
                let b = CGVector(dx: (down.x - origin.x) / size.height, dy: (down.y - origin.y) / size.height)
                let det = a.dx * b.dy - a.dy * b.dx
                let gap = CGVector(dx: target.x - centre.x, dy: target.y - centre.y)
                if hypot(gap.dx, gap.dy) < 2 || round == 4 || det == 0 {
                    check(hypot(gap.dx, gap.dy) < size.height / 2,
                          "The Sanity gauge can be placed over the \(kind) meter: \(hypot(gap.dx, gap.dy)) pt away")
                    check(view.rimMeterForVerification(at: target) == nil
                          && view.hitTest(view.convert(target, to: view.superview)) === view,
                          "The Sanity gauge over the \(kind) meter takes the press")
                    placeSanity(over: kinds, index: index + 1, then: next)
                    return
                }
                // The gauge's own points to the plane's: one Newton step on its projected frame
                let dx = (gap.dx * b.dy - gap.dy * b.dx) / det, dy = (a.dx * gap.dy - a.dy * gap.dx) / det
                overlay.settingsController!.update {
                    $0.overlayLayout.sanity.x += Double(dx); $0.overlayLayout.sanity.y += Double(dy)
                }
                later(0.2) { attempt(round + 1) }
            }
            attempt(0)
        }

        func whoWinsOverModules(_ next: @escaping () -> Void) {
            switchModule(.map) { [self] in
                guard let map = view.designCanvasForVerification(.map) else { fail("The map is a redesigned canvas") }
                let settle: (@escaping () -> Void) -> Void = { [self] proceed in
                    guard map.capturesPointer else { proceed(); return }
                    // The briefing takes the first press, anywhere; it ends there
                    let centre = view.designBoxViewPointForVerification(CGPoint(x: HUDMetric.box.width / 2, y: HUDMetric.box.height / 2))
                    deliver(.leftMouseDown, at: centre); deliver(.leftMouseUp, at: centre)
                    wait("map briefing", until: { !map.capturesPointer }, then: proceed)
                }
                settle { [self] in
                    let bounds = map.hitBounds
                    let quad = [CGPoint(x: bounds.minX, y: bounds.minY), CGPoint(x: bounds.maxX, y: bounds.minY),
                                CGPoint(x: bounds.maxX, y: bounds.maxY), CGPoint(x: bounds.minX, y: bounds.maxY)]
                        .map { view.designBoxViewPointForVerification($0) }
                    let path = CGMutablePath(); path.addLines(between: quad); path.closeSubpath()
                    guard let inside = stride(from: 0.0, through: 100, by: 1).map({ point(.volume, $0) })
                        .first(where: { path.contains($0) && view.rimMeterForVerification(at: $0) != nil }) else {
                        fail("A point of the volume meter lies inside the map's invisible disc area")
                    }
                    check(view.hitTest(view.convert(inside, to: view.superview)) === view, "The HUD takes the press inside the map's area")
                    deliver(.leftMouseDown, at: inside)
                    deliver(.leftMouseDragged, at: CGPoint(x: inside.x - 20, y: inside.y - 20))
                    check(view.rimHeldForVerification == .volume && !map.isDragging,
                          "A press on the meter inside the map's area moves the volume, and the map does not pan")
                    deliver(.leftMouseUp, at: CGPoint(x: inside.x - 20, y: inside.y - 20))
                    let before = (volume, backend.writes.count)
                    deliver(.rightMouseDown, at: inside)
                    check(view.rimHeldForVerification == nil && volume == before.0 && backend.writes.count == before.1,
                          "A right press on the meter does what it does there today and changes no level")
                    if map.isMenuOpen { view.keyDown(with: key(53)) }
                    popUpBlocksRim(next)
                }
            }
        }

        /// With Now Playing's volume pop-up open, a press on the meter only closes the pop-up, and the rim offers
        /// VoiceOver no slider meanwhile. A module switch takes no press on the rim either
        func popUpBlocksRim(_ next: @escaping () -> Void) {
            switchModule(.nowPlaying) { [self] in
                let music = view.nowPlayingCanvasForVerification
                guard let control = music.accessibilityItems.first(where: { $0.id == "volume" }) else { fail("Now Playing has its volume button") }
                let button = view.designBoxViewPointForVerification(CGPoint(x: control.rect.midX, y: control.rect.midY))
                deliver(.leftMouseDown, at: button); deliver(.leftMouseUp, at: button)
                let middle = point(.volume, 50), before = volume
                check(music.isVolumeOpen && view.rimMeterForVerification(at: middle) == nil
                      && view.rimAccessibilityItemsForVerification.isEmpty,
                      "With the volume pop-up open the rim takes no press and offers no VoiceOver slider")
                deliver(.leftMouseDown, at: middle); deliver(.leftMouseUp, at: middle)
                check(!music.isVolumeOpen && volume == before && view.rimHeldForVerification == nil,
                      "The first press outside the pop-up only closes it")
                overlay.selectSystemModule(.eventLog)
                if overlay.isSwitchingSystemModule {
                    check(view.rimMeterForVerification(at: middle) == nil, "The rim takes no press during a module switch")
                }
                wait("Event Log", until: { self.overlay.systemSelectedModule == .eventLog && !self.overlay.isSwitchingSystemModule }) {
                    self.notesMenuBlocksRim(next)
                }
            }
        }

        /// A pinned note's formatting menu takes the next press too: while it is open the rim offers VoiceOver no
        /// slider, and both come back once it closes
        func notesMenuBlocksRim(_ next: @escaping () -> Void) {
            wait("both rim sliders", until: { self.view.rimAccessibilityItemsForVerification.count == Kind.allCases.count }) { [self] in
                guard let anchor = view.notesWorkspacePointForVerification(point(.volume, 50)) else {
                    fail("The volume meter's middle lies in the notes workspace")
                }
                // A drawing note opens its pen colour menu without an editor
                let note = CanvasNote(kind: .drawing, x: anchor.x - 110, y: anchor.y - 60, width: 220, height: 120, isPinned: true,
                                      drawing: NotesDrawing())
                do { try view.installNoteForVerification(note) } catch { fail("Pinned note fixture: \(error)") }
                overlay.performNoteActionForVerification("note:\(note.id):formatColor")
                guard let menu = view.subviews.compactMap({ $0 as? NotesDesktopPopup }).first else { fail("The note's colour menu opens") }
                check(view.rimAccessibilityItemsForVerification.isEmpty,
                      "With a note's formatting menu open the rim offers VoiceOver no slider")
                menu.onClose?()
                check(!view.subviews.contains { $0 is NotesDesktopPopup }
                      && view.rimAccessibilityItemsForVerification.count == Kind.allCases.count,
                      "Once the menu closes VoiceOver finds both rim sliders again")
                overlay.performNoteActionForVerification("note:\(note.id):delete")
                overlay.performNoteActionForVerification("note:\(note.id):confirmDelete")
                check(!overlay.notesForVerification.contains { $0.id == note.id }, "The colour menu's note fixture is removed")
                next()
            }
        }

        /// 6 Muted, the lit part and the thumb dim; a press unmutes and sets the level
        func mute(_ next: @escaping () -> Void) {
            overlay.audio.setOutputVolume(0.5)
            wait("volume 50", until: { self.reading(.volume) == HUDSourceRimMeters.Reading(percent: 50, dimmed: false) }) { [self] in
                let step = Self.cutSampleDegrees * percentPerDegree(.volume)
                let loud = luminance(frame(), at: point(.volume, 50 - step))
                guard let shown = source.rimCueForVerification(.volume)?.opacity else { fail("The volume meter shows its thumb") }
                overlay.audio.setOutputMuted(true)
                wait("muted", until: { self.reading(.volume)?.dimmed == true }) { [self] in
                    let quiet = luminance(frame(), at: point(.volume, 50 - step))
                    let dimmed = source.rimCueForVerification(.volume)?.opacity ?? -1
                    check(quiet < loud * Self.mutedShare, "Muted, the lit rail is dimmer: \(quiet) against \(loud)")
                    check(abs(dimmed - shown * HUDMetric.disabledOpacity) < 0.05, "Muted, the thumb dims with it: \(dimmed)")
                    deliver(.leftMouseDown, at: point(.volume, 40))
                    check(overlay.audio.snapshot.outputMuted == false && abs(volume - 0.4) <= Self.pressTolerance
                          && reading(.volume)?.dimmed == false,
                          "A press on a muted meter unmutes and sets the level")
                    deliver(.leftMouseUp, at: point(.volume, 40))
                    next()
                }
            }
        }

        /// 7 Off, or on a screen that cannot be dimmed, a rail looks as today and takes no press
        func switchOff(_ next: @escaping () -> Void) {
            overlay.settingsController!.update { $0.volumeOnRim = false }
            wait("volume meter off", until: { self.reading(.volume) == nil }) { [self] in
                let image = frame()
                for share in Self.undrawnShares {
                    let level = luminance(image, at: point(.volume, undrawnPercent(share)))
                    check(level < litLevel * 0.5 && level <= stretchTrackLevel + Self.litMargin / 4,
                          "Off, rail (6)'s lower stretch has neither rail nor track, as today: \(level) (lit \(litLevel), track \(stretchTrackLevel))")
                }
                check(view.rimMeterForVerification(at: point(.volume, 50)) == nil
                      && !view.rimAccessibilityItemsForVerification.contains { $0.id == "rim.volume" }
                      && view.rimPresentedForVerification.volume == false,
                      "Off, the volume rails take no press, offer no VoiceOver slider and hold no device watch")
                overlay.settingsController!.update { $0.volumeOnRim = true }
                wait("volume meter on", until: { self.reading(.volume) != nil }) { [self] in
                    backend.undimmable.insert(display)
                    view.rimScreenChanged()
                    check(reading(.brightness) == nil && view.rimMeterForVerification(at: point(.brightness, 50)) == nil
                          && !view.rimAccessibilityItemsForVerification.contains { $0.id == "rim.brightness" },
                          "A screen that cannot be dimmed keeps rail (2) as today with no press and no VoiceOver slider")
                    backend.undimmable.remove(display)
                    view.rimScreenChanged()
                    check(reading(.brightness) != nil, "A screen that can be dimmed again brings the meter back")
                    next()
                }
            }
        }

        /// 8 Brightness follows macOS's change signal; only the open and screen changes read it, never a
        /// timer, a module switch, a settings change or a battery reading
        func liveFollow(_ next: @escaping () -> Void) {
            let reads = backend.reads.count
            backend.systemChange(0.25, on: display)
            wait("brightness 25", timeout: 0.3, until: { self.reading(.brightness)?.percent == 25 }) { [self] in
                check(backend.reads.count == reads + 1, "The change signal brings one read")
                later(2) { [self] in
                    check(backend.reads.count == reads + 1, "Two idle seconds bring no read")
                    switchModules([.notes, .eventLog, .clipboard, .eventLog, .notes]) { [self] in
                        overlay.settingsController!.update { $0.showsCloseHint.toggle() }
                        overlay.update(snapshot: BatterySnapshot(percentage: 40, isPluggedIn: false, isCharging: false,
                                                                 isFullyCharged: false, hasBattery: true),
                                       configuration: overlay.settingsController!.configuration)
                        check(backend.reads.count == reads + 1,
                              "Module switches, a Display setting and a battery reading read no brightness: \(backend.reads.count - reads)")
                        overlay.settingsController!.update { $0.showsCloseHint.toggle() }
                        overlay.audio.setOutputVolume(0.2)
                        check(reading(.volume)?.percent == 20, "A volume change made elsewhere moves the meter")
                        switchModule(.eventLog, then: next)
                    }
                }
            }
        }

        /// 9 On hover the thumb grows inward from its fixed outer edge and the ticks show; Reduce Motion lands it at once
        func hover(_ next: @escaping () -> Void) {
            let value = reading(.volume)?.percent ?? 0, on = point(.volume, value)
            guard let rest = source.rimCueForVerification(.volume) else { fail("The volume meter shows its thumb") }
            let pixel = 0.5 / (view.window?.backingScaleFactor ?? 2)
            let centre = CGPoint(x: rest.face.map(\.x).reduce(0, +) / 4, y: rest.face.map(\.y).reduce(0, +) / 4)
            check(rest.growth == 1 && rest.ticks == 0 && hypot(centre.x - on.x, centre.y - on.y) <= pixel,
                  "At rest the thumb sits centred on the rail's centre line, with no ticks")
            deliver(.mouseMoved, at: on)
            guard let grown = source.rimCueForVerification(.volume) else { fail("The hovered meter shows its thumb") }
            check(source.rimHovered == .volume && abs(grown.growth - HUDSliderThumb.growth) < 0.001 && grown.ticks == 1,
                  "On hover the thumb grows as the app's slider does and the ticks show")
            check(zip(rest.face.prefix(2), grown.face.prefix(2)).allSatisfy { hypot($0.x - $1.x, $0.y - $1.y) <= pixel },
                  "The thumb's outer edge stays put as it grows")
            if !HUDRuntimeAppearance.reduceMotion {
                check(source.rimThumbAnimatesForVerification(.volume), "With motion on the thumb grows over time")
            }
            let away = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
            deliver(.mouseMoved, at: away)
            check(source.rimHovered == nil && source.rimCueForVerification(.volume).map { $0.growth == 1 && $0.ticks == 0 } == true,
                  "Moving off settles the thumb and hides the ticks")
            overlay.settingsController!.update { $0.reduceMotion = true }
            settled { [self] in
                deliver(.mouseMoved, at: point(.volume, value))
                check(source.rimCueForVerification(.volume)?.growth == HUDSliderThumb.growth
                      && !source.rimThumbAnimatesForVerification(.volume),
                      "Under Reduce Motion the thumb grows at once")
                deliver(.mouseMoved, at: away)
                overlay.settingsController!.update { $0.reduceMotion = false }
                settled(then: next)
            }
        }

        /// 10 A held press holds the ring still while the pointer moves
        func gyro(_ next: @escaping () -> Void) {
            let pressed = point(.volume, 50)
            deliver(.leftMouseDown, at: pressed)
            guard let before = source.currentCameraForVerification?.worldRoot else { fail("The ring is drawn") }
            let screen = view.window!.screen!.frame
            overlay.systemPointerLocationProviderForVerification = { CGPoint(x: screen.minX + screen.width * 0.8, y: screen.minY + screen.height * 0.75) }
            view.setPointerForVerification(CGPoint(x: 0.6, y: -0.5))
            deliver(.leftMouseDragged, at: point(.volume, 60))
            later(0.4) { [self] in
                let after = source.currentCameraForVerification?.worldRoot
                check(after == before, "The ring does not turn under a held press")
                deliver(.leftMouseUp, at: point(.volume, 60))
                centrePointer()
                view.setPointerForVerification(.zero)
                settled(then: next)
            }
        }

        /// 11 VoiceOver finds an Output volume and a Brightness slider on the arcs and can step them
        func voiceOver(_ next: @escaping () -> Void) {
            overlay.audio.setOutputVolume(0.55)
            backend.systemChange(0.6, on: display)
            wait("VoiceOver levels", until: { self.reading(.volume)?.percent == 55 && self.reading(.brightness)?.percent == 60 }) { [self] in
                let range = HUDSlider.Range.percent
                func role(_ percent: Double, _ description: String) -> HUDAccessibilityItem.Role {
                    .slider(value: percent, minimum: range.minimum, maximum: range.maximum, step: range.step, description: description)
                }
                let items = view.rimAccessibilityItemsForVerification
                let volumeLabel = L10n.text("Output volume", "输出音量"), brightnessLabel = L10n.text("Brightness", "亮度")
                check(items.first { $0.id == "rim.volume" }.map { $0.label == volumeLabel && $0.role == role(55, HUDValueFormat.percent.string(55)) } == true
                      && items.first { $0.id == "rim.brightness" }.map { $0.label == brightnessLabel && $0.role == role(60, HUDValueFormat.percent.string(60)) } == true,
                      "VoiceOver finds an Output volume slider at 55 % and a Brightness slider at 60 %")
                overlay.audio.setOutputMuted(true)
                check(view.rimAccessibilityItemsForVerification.first { $0.id == "rim.volume" }?.role == role(55, L10n.text("MUTED", "已静音")),
                      "A muted output reads MUTED")
                func slider(_ label: String) -> NSSlider? {
                    view.subviews.compactMap { $0 as? NSSlider }.first { !$0.isHidden && $0.accessibilityLabel() == label }
                }
                guard let volumeSlider = slider(volumeLabel), let brightnessSlider = slider(brightnessLabel) else {
                    fail("The rim's slider stand-ins are in the HUD")
                }
                _ = volumeSlider.accessibilityPerformIncrement()
                _ = brightnessSlider.accessibilityPerformIncrement()
                check(abs(volume - 0.56) < 0.0001 && overlay.audio.snapshot.outputMuted == false,
                      "An increment unmutes and writes 56 %: \(volume)")
                check(backend.writes.last.map { abs($0.level - 0.61) < 0.0001 && $0.display == display } == true,
                      "An increment writes 61 % to the HUD's screen")
                next()
            }
        }

        /// 14 The profile card's entries survive a rim change, and the rim's cut survives the profile's refresh
        func profileSplit(_ next: @escaping () -> Void) {
            let rimIDs = Set(Kind.allCases.flatMap { kind in meters.meter(kind).rails.flatMap { [$0.id, $0.track] + $0.filled } })
            func profile() -> [HUDSourceID: [String: Double]] { source.frameBuilder.desktopProperties.filter { !rimIDs.contains($0.key) } }
            func rim() -> [HUDSourceID: [String: Double]] { source.frameBuilder.desktopProperties.filter { rimIDs.contains($0.key) } }
            let card = profile()
            check(!card.isEmpty, "Personal ID's card writes its own entries (level fill, glow)")
            overlay.audio.setOutputVolume(0.36)
            check(reading(.volume)?.percent == 36 && profile() == card, "A rim change leaves Personal ID's level fill and glow as they were")
            let cuts = source.frameBuilder.desktopCuts, entries = rim()
            check(!cuts.isEmpty, "The meters cut their rails")
            overlay.settingsController!.update { $0.language = .simplifiedChinese }
            later(0.3) { [self] in
                check(source.frameBuilder.desktopCuts == cuts && rim() == entries,
                      "A language change, which refreshes the profile card, keeps the rim's cut and entries")
                overlay.settingsController!.update { $0.language = .english }
                later(0.3, next)
            }
        }

        /// 13 The exported picture draws the thumb at both ends of both meters: its face inside the meter and
        /// its near-black core at the value
        func export(_ next: @escaping () -> Void) {
            let ends: [(Kind, Double)] = [(.volume, 0), (.volume, 100), (.brightness, 0), (.brightness, 100)]
            func end(_ index: Int) {
                guard index < ends.count else { next(); return }
                let (kind, percent) = ends[index]
                let share = HUDSourceRimMeters.share(percent)
                if kind == .volume { overlay.audio.setOutputVolume(share) } else { backend.systemChange(share, on: display) }
                wait("\(kind) at \(percent) %", until: { self.reading(kind)?.percent == percent }) { [self] in
                    guard let cue = source.rimCueForVerification(kind) else { fail("The \(kind) meter shows its thumb at \(percent) %") }
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent("rim-\(UUID().uuidString).png")
                    defer { try? FileManager.default.removeItem(at: url) }
                    let scale: CGFloat = 2
                    do { try view.writePNG(to: url, scale: scale, presentation: false, background: .black) }
                    catch { fail("The HUD exports a picture: \(error)") }
                    guard let file = CGImageSourceCreateWithURL(url as CFURL, nil),
                          let image = CGImageSourceCreateImageAtIndex(file, 0, nil) else { fail("The exported picture reads back") }
                    let centre = CGPoint(x: cue.face.map(\.x).reduce(0, +) / 4, y: cue.face.map(\.y).reduce(0, +) / 4)
                    let along = CGVector(dx: cue.face[1].x - cue.face[0].x, dy: cue.face[1].y - cue.face[0].y)
                    // Halfway between the core's end and the face's end, on the side toward the meter's middle
                    let core = HUDSliderThumb.coreSize.width / HUDSliderThumb.size.width
                    let reach = (core / 2 + 0.5) / 2 * (percent == 0 ? 1 : -1)
                    let face = CGPoint(x: centre.x + along.dx * reach, y: centre.y + along.dy * reach)
                    check(matches(colour(image, at: face, scale: scale), HUDColor.lightFace),
                          "The exported \(kind) thumb at \(percent) % shows its light face inside the meter")
                    check(matches(colour(image, at: centre, scale: scale), HUDColor.nearBlack),
                          "The exported \(kind) thumb at \(percent) % shows its near-black core at the value")
                    end(index + 1)
                }
            }
            end(0)
        }

        /// 12 The device watch and the brightness signal run while the HUD is open and stop with its close;
        /// a reopen reads the brightness once
        func lifecycle(_ next: @escaping () -> Void) {
            check(overlay.audio.isRunning && overlay.audioLeases.isHeld, "The rim holds the device watch while the HUD is open")
            switchModules([.volume, .eventLog]) { [self] in
                check(overlay.audio.isRunning, "Volume's page and back leave the watch running")
                overlay.closeSystemOverlay()
                wait("close", until: { self.overlay.systemPhase == .closed }) { [self] in
                    check(!overlay.audio.isRunning && !overlay.audioLeases.isHeld && backend.liveRegistrations.isEmpty,
                          "The close stops the device watch and ends the brightness registration")
                    let reads = backend.reads.count
                    overlay.initialModuleRequest = .eventLog
                    check(overlay.toggleSystemOverlay(snapshot: .unavailable, configuration: overlay.settingsController!.configuration),
                          "The HUD opens again")
                    wait("reopen", until: { self.overlay.systemPhase == .open }) { [self] in
                        view = NSApp.windows.compactMap { $0.contentView as? SystemHUDView }.first!
                        check(backend.reads.count == reads + 1 && backend.liveRegistrations.count == 1 && reading(.brightness) != nil,
                              "A reopen reads the brightness once and registers once")
                        // The File Shelf drag's hide and restore needs a real drag: the owner's manual check
                        next()
                    }
                }
            }
        }

        /// 15 A source failure leaves the fallback shell with no rim
        func sourceFailure(_ next: @escaping () -> Void) {
            let middle = point(.volume, 50)
            source.onFailure?("Injected source failure for the rim check")
            check(view.sourceFailureForVerification != nil, "The source failure reaches the HUD")
            check(!view.rimPresentedForVerification.volume && !view.rimPresentedForVerification.brightness
                  && !overlay.audioLeases.isHeld && backend.liveRegistrations.isEmpty
                  && view.rimAccessibilityItemsForVerification.isEmpty && view.rimMeterForVerification(at: middle) == nil,
                  "The fallback shell holds no rim lease, no brightness registration and no rim slider, and its presses route as before")
            overlay.closeSystemOverlay()
            wait("final close", until: { self.overlay.systemPhase == .closed }) { [self] in
                cleanup()
                print("PASS: \(count) rim assertions; fixture, cut, press and drag, band and wheel, who wins, mute, switches, live follow, hover, gyro, VoiceOver, profile split, export, lifecycle and source failure")
                RimHUDVerification.session = nil
                NSApp.terminate(nil)
            }
        }

        // MARK: Helpers

        var source: HUDSourceWatchView {
            guard let source = view.sourceWatchForVerification else { fail("The source shell renders") }
            return source
        }
        var meters: HUDSourceRimMeters {
            guard let meters = source.rimMetersForVerification else { fail("The rim's geometry is read from the document") }
            return meters
        }
        var backend: HUDBrightnessFixtureBackend {
            guard let fixture = overlay.brightness.backendForVerification as? HUDBrightnessFixtureBackend else {
                fail("The diagnostic run's brightness is the fixture")
            }
            return fixture
        }
        var volume: Double { overlay.audio.snapshot.outputVolume ?? -1 }
        func reading(_ kind: Kind) -> HUDSourceRimMeters.Reading? { source.rimReadings[kind] }

        /// The output's volume, or the last brightness written to the HUD's screen
        func level(_ kind: Kind) -> Double {
            switch kind {
            case .volume: return volume
            case .brightness: return backend.writes.last.map { $0.display == display ? $0.level : -1 } ?? -1
            }
        }

        func point(_ kind: Kind, _ percent: Double) -> CGPoint {
            guard let point = source.rimPointForVerification(kind, percent: percent) else { fail("The \(kind) meter projects at \(percent) %") }
            return point
        }

        /// Twice the last tenth of the meter past its `end` (0 or 100), off the rail
        func beyond(_ kind: Kind, end: Double) -> CGPoint {
            let range = HUDSlider.Range.percent, tenth = (range.maximum - range.minimum) / 10
            let at = point(kind, end), inner = point(kind, end == range.minimum ? end + tenth : end - tenth)
            return CGPoint(x: at.x + 2 * (at.x - inner.x), y: at.y + 2 * (at.y - inner.y))
        }

        /// Percent of a meter per degree of its arc
        func percentPerDegree(_ kind: Kind) -> Double {
            let m = meters.meter(kind)
            return HUDSlider.Range.percent.maximum / (abs(m.full - m.zero) * 180 / .pi)
        }

        /// The volume percent `share` of the way along rail (6), from its lower end
        func undrawnPercent(_ share: Double) -> Double {
            let six = meters.meter(.volume).rails[0].fractions
            return (six.lowerBound + share * (six.upperBound - six.lowerBound)) * HUDSlider.Range.percent.maximum
        }

        func cutPair(_ image: CGImage, _ kind: Kind, _ percent: Double) -> (lit: Double, track: Double) {
            let step = Self.cutSampleDegrees * percentPerDegree(kind)
            return (luminance(image, at: point(kind, percent - step)), luminance(image, at: point(kind, percent + step)))
        }

        func lit(_ lit: Double, over track: Double) -> Bool { lit > track + Self.litMargin && lit > track * Self.litRatio }

        func frame() -> CGImage {
            do { return try source.renderedImageForVerification() } catch { fail("The source shell draws a frame: \(error)") }
        }

        /// The mean of a 3 x 3 pixel patch's channels (0 to 255) around a view point
        func luminance(_ image: CGImage, at point: CGPoint) -> Double {
            let channels = patch(image, at: point, scale: CGFloat(image.width) / view.bounds.width, side: 3)
            return channels.reduce(0, +) / Double(channels.count)
        }

        func colour(_ image: CGImage, at point: CGPoint, scale: CGFloat) -> [Double] { patch(image, at: point, scale: scale, side: 1) }

        /// Red, green and blue of every pixel in a `side` x `side` patch, in device RGB
        func patch(_ image: CGImage, at point: CGPoint, scale: CGFloat, side: Int) -> [Double] {
            let x = Int((point.x * scale).rounded()) - side / 2, y = Int((point.y * scale).rounded()) - side / 2
            guard x >= 0, y >= 0, x + side <= image.width, y + side <= image.height,
                  let cropped = image.cropping(to: CGRect(x: x, y: y, width: side, height: side)) else {
                fail("The sample at \(point) lies inside the picture")
            }
            var bytes = [UInt8](repeating: 0, count: side * side * 4)
            let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                              bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                context.draw(cropped, in: CGRect(x: 0, y: 0, width: side, height: side))
                return true
            }
            guard drawn else { fail("The sample at \(point) can be read") }
            return stride(from: 0, to: bytes.count, by: 4).flatMap { [Double(bytes[$0]), Double(bytes[$0 + 1]), Double(bytes[$0 + 2])] }
        }

        func matches(_ sample: [Double], _ token: CGColor) -> Bool {
            guard let expected = token.converted(to: CGColorSpaceCreateDeviceRGB(), intent: .defaultIntent, options: nil)?.components,
                  expected.count >= 3, sample.count == 3 else { return false }
            return (0..<3).allSatisfy { abs(sample[$0] - Double(expected[$0]) * 255) <= Self.colourTolerance }
        }

        func deliver(_ type: NSEvent.EventType, at point: CGPoint) {
            if type == .leftMouseDown || type == .rightMouseDown || type == .mouseMoved {
                check(view.bounds.contains(point), "The rim fixture's point lies on the HUD")
            }
            guard let window = view.window,
                  let event = NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                 context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else {
                fail("Could not make the rim fixture's pointer event")
            }
            switch type {
            case .mouseMoved: view.mouseMoved(with: event)
            case .leftMouseDown: view.mouseDown(with: event)
            case .leftMouseDragged: view.mouseDragged(with: event)
            case .leftMouseUp: view.mouseUp(with: event)
            case .rightMouseDown: view.rightMouseDown(with: event)
            default: fail("The rim fixture sends no \(type) event")
            }
        }

        /// A vertical wheel event at a view point, delivered as AppKit would to the HUD
        func scroll(at point: CGPoint) {
            guard view.bounds.contains(point),
                  let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -40, wheel2: 0, wheel3: 0),
                  let initial = NSEvent(cgEvent: wheel) else { fail("Could not create the rim fixture's wheel event") }
            // A directly delivered CG event has no AppKit window: place its Cocoa location at the point
            let target = view.convert(point, to: nil), observed = initial.locationInWindow
            wheel.location = CGPoint(x: wheel.location.x + target.x - observed.x, y: wheel.location.y - target.y + observed.y)
            guard let event = NSEvent(cgEvent: wheel) else { fail("Could not wrap the rim fixture's wheel event") }
            view.scrollWheel(with: event)
        }

        func key(_ code: UInt16) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                             windowNumber: view.window!.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
                             isARepeat: false, keyCode: code)!
        }

        func centrePointer() {
            let frame = NSScreen.main!.frame
            overlay.systemPointerLocationProviderForVerification = { CGPoint(x: frame.midX, y: frame.midY) }
        }

        func switchModule(_ module: HUDModule, then next: @escaping () -> Void) {
            overlay.selectSystemModule(module)
            wait("\(module)", until: { self.overlay.systemSelectedModule == module && !self.overlay.isSwitchingSystemModule }) { [self] in
                settled(then: next)
            }
        }

        func switchModules(_ modules: [HUDModule], then next: @escaping () -> Void) {
            guard let first = modules.first else { next(); return }
            switchModule(first) { [self] in switchModules(Array(modules.dropFirst()), then: next) }
        }

        /// Until the drawn meter stops moving (a settings change eases the camera)
        func settled(then next: @escaping () -> Void) {
            var last: CGPoint?, still = 0
            wait("the ring settles", until: {
                let current = self.view.sourceWatchForVerification?.rimPointForVerification(.volume, percent: 50)
                defer { last = current }
                guard let point = current, let previous = last, hypot(point.x - previous.x, point.y - previous.y) < 0.01 else {
                    still = 0; return false
                }
                still += 1
                return still >= 3
            }, then: next)
        }

        func later(_ delay: TimeInterval, _ action: @escaping () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [self] in if !done { action() } }
        }

        func wait(_ label: String, timeout: TimeInterval = 15, until condition: @escaping () -> Bool, then action: @escaping () -> Void) {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            func poll() {
                guard !done else { return }
                if condition() { action(); return }
                if ProcessInfo.processInfo.systemUptime > deadline { fail("Timed out: " + label) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: poll)
            }
            poll()
        }

        func check(_ value: Bool, _ message: String) { count += 1; if !value { fail(message) } }
        func cleanup() { done = true; if let monitor { NSEvent.removeMonitor(monitor) }; overlay.systemPointerLocationProviderForVerification = nil }
        func fail(_ message: String) -> Never {
            fputs("FAIL: Rim \(count): \(message)\n", stderr); cleanup(); overlay.forceCloseSystemOverlay(); preconditionFailure(message)
        }
    }
}
