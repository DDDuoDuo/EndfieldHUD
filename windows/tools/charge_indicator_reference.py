#!/usr/bin/env python3
"""Power/charge oracle: extract unchanged Mac source bodies into a data-only
fixture harness, then compact the Swift reference output for native tests.

  charge_indicator_reference.py ROOT OUTPUT        # extraction (no app/HUD)
  charge_indicator_reference.py --compact OUTPUT   # writes charge-indicator-source.json

The Swift harness never constructs AppDelegate, OverlayController, the HUD or a
battery monitor, and reads no power source, user data, clipboard or account."""
import hashlib, json, pathlib, sys

PINS = {
    'Sources/ChargeIndicatorView.swift': '73d6ce78ee60009070e8efc802fa227c8be4da78cbeff6afa208c748eccf0c84',
    'Sources/HUDChargeBadge.swift': '255bf189221a71518e6897878028bd82933cff4de0ca32f4860e22d1b763105f',
    'Sources/HUDChargeMetric.swift': 'c839c7450719c597b3bff34650406f0eafe129aa07f92c8ba569e259e1200c57',
    'Sources/DisplayPolicy.swift': '141b7757b3428203f2ce0d12981d9aa9ecb9c9ff18c667c599dbea1d37c20dfe',
    'Sources/OverlayGeometry.swift': 'dc65c008999b6b629c4b5215d890ebb16323498cd1c08d3c9922a9be4f6b0b56',
    'Sources/DeviceBatteryProvider.swift': '0514115fcb7947d8f4bfa32ca905ba260bf2ea9b1876364ec64e691c5c8bbfe4',
    'Sources/SystemEventRecorder.swift': '2f26929cbe0b194d358565eb19e74265bea59974c587a88acf11fbe8b8144594',
    'Sources/AppDelegate.swift': 'd0c05038d3781712199bc70dc006b493fe9769420f0888d40fb920c1f790b349',
    'Sources/Models.swift': '6e3c7203525d21209b2aa320ee796443d7915a5b517d35ca13e58d99c87a3072',
    'Sources/HUDDeploymentFlicker.swift': 'e70a01035068f06ed4b82baf814e86450d49d8db8073cfef5a03532ac010f0b2',
    'Sources/BatteryMonitor.swift': '14780312feeaf1e979234063c26a11f975a03153c922c22206f23a087a06793d',
    'Sources/BatteryCapacity.swift': 'c3721960e2f2178d94d23f019866a4358f6a7e27a3199c0ce7b2094b030ec9e4',
    'Sources/OverlayController.swift': 'dd1671e9ebec95be7f77f9c14fb9ab4538f49e0b904d1fbd34b5c53770bd11aa',
    'Sources/SystemHUDView.swift': '91d12f1c0a9ba3c7f6ea164313dd491fddab391f6dabb2d7ea09d297c8da8aa1',
    'Sources/HUDDesignMotion.swift': '06da9fe1989d3d42f5fa5b4491e2a0decce82253b1726baea8250eefe3201725',
    'Sources/HUDPlacementEditor.swift': '2822ed9bcd92f1b64538a653d008cedb19d67850517fb92ace0b525acd4d6b3c',
}


def block(text, marker):
    assert text.count(marker) == 1, marker
    start = text.index(marker); opening = text.index('{', start); level = 1; end = opening + 1
    while level:
        level += (text[end] == '{') - (text[end] == '}'); end += 1
    return text[start:end]


def between(text, start, end):
    assert text.count(start) == 1 and text.count(end) == 1, (start, end)
    return text[text.index(start):text.index(end, text.index(start))]


def line(text, needle):
    rows = [row for row in text.splitlines() if needle in row]
    assert len(rows) == 1, needle
    return rows[0].strip()


def compact(out):
    reference = json.loads((out / 'reference.json').read_text())
    provenance = json.loads((out / 'provenance.json').read_text())
    nodes, identities = [], {}

    def intern(layer):
        value = dict(layer)
        value['children'] = [intern(child) for child in value.get('children', [])]
        key = json.dumps(value, sort_keys=True, separators=(',', ':'), ensure_ascii=False)
        if key not in identities:
            identities[key] = len(nodes); nodes.append(value)
        return identities[key]

    trees = []
    for original in reference['trees']:
        item = {key: value for key, value in original.items() if key != 'layer'}
        item['root'] = intern(original['layer'])
        trees.append(item)
    unsupported = reference['unsupported']
    # Only the known source shadow on the backing shadow layer is outside the
    # plain layer rasterizer; it is reproduced by the native scene.
    assert all(issue['category'] in ('metadata-only-animation',) or issue['feature'] in ('layer delegate (not executed)',)
               for issue in unsupported), unsupported[:4]
    fixture = {key: value for key, value in reference.items() if key not in ('trees', 'unsupported')}
    fixture.update({'sourceSHA256': provenance['sources'], 'constants': provenance['constants'],
                    'nodes': nodes, 'trees': trees,
                    'scope': 'Detached unmodified ChargeIndicatorView/HUDChargeBadge/policy bodies, frozen Core Animation '
                             'clock. No live HUD, OverlayController, AppDelegate, battery provider or user data.'})
    (out / 'charge-indicator-source.json').write_text(json.dumps(fixture, separators=(',', ':'), ensure_ascii=False) + '\n')
    print(f"Exported {len(trees)} indicator trees, {len(nodes)} unique nodes, "
          f"{sum(len(t['samples']) for t in reference['timelines'])} timeline samples")


def extract(root, out):
    out.mkdir(parents=True, exist_ok=True)
    for name, expected in PINS.items():
        assert hashlib.sha256((root / name).read_bytes()).hexdigest() == expected, \
            'Source changed; review extraction before updating pin: ' + name
    models = (root / 'Sources/Models.swift').read_text()
    recorder = (root / 'Sources/SystemEventRecorder.swift').read_text()
    delegate = (root / 'Sources/AppDelegate.swift').read_text()
    indicator = (root / 'Sources/ChargeIndicatorView.swift').read_text()
    badge = (root / 'Sources/HUDChargeBadge.swift').read_text()
    overlay = (root / 'Sources/OverlayController.swift').read_text()
    hud = (root / 'Sources/SystemHUDView.swift').read_text()
    geometry = (root / 'Sources/OverlayGeometry.swift').read_text()
    editor = (root / 'Sources/HUDPlacementEditor.swift').read_text()
    motion = (root / 'Sources/HUDDesignMotion.swift').read_text()

    normalization = between(models, '        let raw = accentHex.trimmingCharacters', '        result.hudScale = Self.clamp(')
    fixture = '''import AppKit
import QuartzCore
// Data-only harness around extracted Models.swift, SystemEventRecorder and
// AppDelegate battery bodies. Everything else is an explicit inert stand-in.
''' + block(models, 'enum AppLanguage: String, CaseIterable') + '\n' + block(models, 'enum OverlayTheme: String') + '\n' + block(models, 'enum OverlayPlacement: String') + '\n' \
        + block(models, 'struct OverlayPosition: Equatable') + '''
struct AppConfiguration: Equatable {
    var displayMode: DisplayMode
    var displayDuration: Double
    var accentHex: String
    var theme: OverlayTheme = .dark
    var scale: Double = 1
    var placement: OverlayPlacement = .topCenter
    var customPosition: OverlayPosition = OverlayPosition()
    var chargeBarLength: Double? = nil
    var batteryAlertsEnabled = true
    var alertMetric: HUDChargeMetric = .battery
    static let defaults = AppConfiguration(displayMode: .whenChargingStarts, displayDuration: 3, accentHex: "FAD41F")
    var normalized: AppConfiguration {
''' + normalization + '''        return result
    }
''' + block(models, '    static func clamp<Value: BinaryFloatingPoint>') + '\n' + block(models, '    var accentColor: NSColor') + '''
}
// OverlayGeometry.editorStripSize reads the strip's bubble clearance and
// editorStripFrame its placement maths (frame, verbatim); the strip itself
// (the design library) is not compiled here.
enum HUDPlacementEditor {
    ''' + line(editor, 'static let bubbleClearance: CGFloat') + '''
''' + block(editor, '    static func frame(size: CGSize, beside target: CGRect, within bounds: CGRect, gap: CGFloat) -> CGRect') + '''
}
// ChargeIndicatorView clears its animations through the design library's
// HUDMotion; only that function is compiled here, verbatim.
enum HUDMotion {
''' + block(motion, '    static func removeAnimations(in layer: CALayer)') + '''
}
enum RecorderKind: String { case powerConnected, powerDisconnected, batteryStateChanged }
final class RecorderLog { var rows: [[String: Any]] = []
    func record(kind: RecorderKind, metadata: [String: String]) { rows.append(["kind": kind.rawValue, "metadata": metadata]) } }
final class BatteryRecorderFixture {
    let log = RecorderLog()
    private var battery: BatterySnapshot?
''' + block(recorder, '    func receiveBattery(_ value: BatterySnapshot)') + '\n' \
        + block(recorder, '    private static func batteryState(_ value: BatterySnapshot)').replace('private ', '', 1) + '''
}
final class OverlayStub {
    var log: [String] = []
    var isVisible = false, isPersistent = false, isEditingPosition = false
    var macHasBattery = false
    var isSystemOverlayActive = false, isProjectionActive = false
    let eventRecorder = BatteryRecorderFixture()
    static func describe(_ s: BatterySnapshot) -> String {
        "p=\\(s.percentage.map(String.init) ?? "nil"),b=\\(s.hasBattery ? 1 : 0),a=\\(s.isPluggedIn ? 1 : 0),c=\\(s.isCharging ? 1 : 0),f=\\(s.isFullyCharged ? 1 : 0)"
    }
    func update(snapshot: BatterySnapshot, configuration: AppConfiguration, preview: Bool = false) {
        log.append("update(\\(Self.describe(snapshot)),preview=\\(preview ? 1 : 0))") }
    func show(persistent: Bool, duration: Double, replay: Bool = false) {
        // OverlayController.show guards; visibility follows its synchronous state.
        guard !isEditingPosition, !isSystemOverlayActive, !isProjectionActive else { log.append("show-ignored"); return }
        log.append("show(persistent=\\(persistent ? 1 : 0),duration=\\(duration),replay=\\(replay ? 1 : 0))")
        isVisible = true; isPersistent = persistent }
    func hide() { log.append("hide"); isPersistent = false; isVisible = false }
}
final class MenuItemStub { var title = "" }
final class StatusButtonStub { var toolTip: String? }
final class StatusItemStub { var button: StatusButtonStub? = StatusButtonStub() }
final class ConfigurationSource { var configuration = AppConfiguration.defaults }
final class AppDelegateBatteryFixture {
    let overlay = OverlayStub()
    let store = ConfigurationSource(), hudSettings = ConfigurationSource()
    let batteryMenuItem = MenuItemStub()
    var statusItem: StatusItemStub? = StatusItemStub()
    var terminating = false, suspended = false
    var snapshot: BatterySnapshot?
    var presentedSnapshot: BatterySnapshot?
    var previewSnapshot: BatterySnapshot?
''' + block(delegate, '    private var macHasBattery = false {').replace('private ', '', 1) + '\n' \
        + '\n'.join(block(delegate, marker).replace('@objc ', '', 1).replace('private ', '', 1) for marker in [
        '    private func receive(_ next: BatterySnapshot)', '    private func presentLatestSnapshot()',
        '    private func displayAction(for value: BatterySnapshot, previous: BatterySnapshot?,',
        '    private func apply(_ action: DisplayAction)', '    private func updateMenu(_ value: BatterySnapshot)',
        '    private var previewValue: BatterySnapshot', '    @objc private func preview(_ sender: Any?)']) + '\n' \
        + between(delegate, '    private static let demoSnapshot = BatterySnapshot(', '    private func editPosition()').replace('private ', '', 1) + '''
}
'''
    (out / 'ChargeReferenceFixture.swift').write_text(fixture)
    constants = {
        'indicatorCanvas': line(indicator, 'static let canvasSize = NSSize('),
        'indicatorEntrance': line(indicator, 'static let entranceDuration: TimeInterval'),
        'indicatorExit': line(indicator, 'static let exitDuration: TimeInterval'),
        'bannerTitleWidth': line(indicator, 'private static let bannerTitleWidth'),
        'entranceSequence': between(indicator, '        apply(.hidden, duration: 0)\n        apply(.circle, duration: 0.18)',
                                    '        schedule(after: Self.entranceDuration, token: token)'),
        'exitSequence': between(indicator, '        apply(.circle, duration: 0.30)\n        schedule(after: 0.30',
                                '            CATransaction.setCompletionBlock'),
        'hoverDuration': line(indicator, 'let duration = animated && !reduceMotion ? 0.16 : 0'),
        'morphDuration': '0.26 x%d (setStage, morphEmbeddedStage)' % indicator.count('apply(stage, duration: animated && !reduceMotion ? 0.26 : 0)'),
        'badgeCenter': line(badge, 'static let center = CGPoint('),
        'badgeScale': line(badge, 'static let rendererScale: CGFloat'),
        'badgeEntranceDelay': line(badge, 'static let entranceDelay: TimeInterval'),
        'badgeCompactHold': line(badge, 'static let compactHoldDuration: TimeInterval'),
        'badgeEntranceFlicker': line(badge, 'HUDDeploymentFlicker.apply(to: [badge.renderer.embeddedContentLayer], opening: true,') + ' '
                                + line(badge, 'duration: 0.18, delay: 0.14,'),
        'badgeExitFlicker': line(badge, 'duration: 0.11, delay: 0.07, reducedMotion: HUDRuntimeAppearance.reduceMotion)'),
        'badgeHoverInset': line(badge, 'let rect = isHovered ? Self.compactHitRect.insetBy(dx: -2.5, dy: -2.5) : hitRect'),
        'chargeSourceOffset': line(hud, 'private var chargeSourceOffset: CGFloat { usesSourceShell ? 38 : 0 }'),
        'positionEditor': block(overlay, '    private func installPositionEditor()'),
        'positionEditorLayout': block(overlay, '    private func layout(anchor: NSPoint, screen: NSRect)'),
        'positionEditorChanged': block(overlay, '    private func editorChanged(_ id: String, value: Double, final: Bool)'),
        'positionConfirm': block(overlay, '    private func confirmPosition()'),
        'positionKeys': line(overlay, 'root.onKey = { [weak self] keyCode in self?.editorStrip?.canvas.editor?.key(keyCode) ?? false }'),
        'editorStripScale': line(geometry, 'static let editorStripScale: CGFloat'),
        'dismissalClamp': line(overlay, 'requestedDuration = duration.isFinite ? min(60, max(1, duration)) : 5'),
        'panelLevel': line(overlay, 'static let overlayLevel = NSWindow.Level.statusBar'),
        'panelBehavior': line(overlay, 'collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]'),
    }
    pins = {name: hashlib.sha256((root / name).read_bytes()).hexdigest() for name in PINS}
    (out / 'provenance.json').write_text(json.dumps({'sources': pins, 'sourceModified': False, 'liveHUDConstructed': False,
                                                     'constants': constants}, indent=2, ensure_ascii=False) + '\n')


if __name__ == '__main__':
    if len(sys.argv) == 3 and sys.argv[1] == '--compact':
        compact(pathlib.Path(sys.argv[2]))
    elif len(sys.argv) == 3:
        extract(pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]))
    else:
        sys.exit('Usage: charge_indicator_reference.py ROOT OUTPUT | --compact OUTPUT')
