import Foundation
import CoreGraphics

/// Map & Operation's rules and limits, defined once. Values worked out from map
/// geometry (bordering, unlock costs, wild ground) are not here: the map's
/// generator stores them in Terra.bin, which the Windows port reads too.
enum MapOperationRules {
    /// `operations.json`'s schema version.
    static let fileVersion = 1
    static let maximumFileBytes = 1024 * 1024
    static let maximumAssignments = 64
    static let maximumOperations = 8
    static let maximumChecklistItemsPerOperation = 32
    static let maximumChecklistItems = 1024
    /// Text limits count Unicode scalars, so the largest legal file stays bounded.
    static let maximumTitleLength = 60
    static let maximumItemLength = 80
    /// Survey points for the first full clear of an assignment.
    static let onTimeAward = 2
    static let lateAward = 1
    /// Survey points stop here, and no cycle starts after the last one, so a
    /// saved file never holds a value that could overflow.
    static let maximumSurveyPoints = 999
    static let maximumCycle = 999
    /// Survey radii in cell widths: around a cleared operation, and around each
    /// operation on an assignment's first full clear.
    static let operationSurveyRadius: CGFloat = 1.6
    static let assignmentSurveyRadius: CGFloat = 2.4
    /// A point picks the nearest cell within this many cell radii (the demo's `cellAt`).
    static let cellHitRadius: CGFloat = 1.05
    /// Codename limits by script (`MapOperationText.codename`): Latin letters
    /// and digits, Han only, kana with kanji, or Hangul.
    static let codenameLatinLength = 14
    static let codenameHanLength = 2
    static let codenameKanaHangulLength = 10
    /// The codename scripts, as the demo's `cleanCodename` reads them: Han with
    /// the compatibility ideographs, kana with the phonetic extensions, and Hangul
    /// syllables, jamo and compatibility jamo.
    static let codenameHan: [ClosedRange<UInt32>] = [MapOperationCodeTable.hanScalars, 0xF900...0xFAFF]
    static let codenameKana: [ClosedRange<UInt32>] = [MapOperationCodeTable.kanaScalars, 0x31F0...0x31FF]
    static let codenameHangul: [ClosedRange<UInt32>] = [MapOperationCodeTable.hangulFirst...MapOperationCodeTable.hangulLast,
                                                         0x1100...0x11FF, 0x3130...0x318F]
    /// Assignment codes: two letters, padded with X.
    static let codeLength = 2
    static let codePadding: Character = "X"
    /// The operation focus presets (MAC-PLAN D7), in the style of
    /// `WorkModeCanvas.presets`, for the shared picker builder.
    static let focusPresets: [TimeInterval] = [15 * 60, 25 * 60, 50 * 60]
    /// The focus length of a new operation: the middle preset.
    static let defaultFocus: TimeInterval = focusPresets[1]
    /// Edits within this window are saved together.
    static let saveMergeWindow: TimeInterval = 0.3

    /// Operation placement (the demo's `placeOps`): random spots on the sector's
    /// cells, seeded per assignment, kept apart by `MapOperationMetric.operationSpacing`.
    enum Placement {
        static let tries = 260
        /// How far from a cell's centre a spot may fall, in cell radii.
        static let jitter: CGFloat = 0.62
        /// Score: spacing kept (weight), distance to the previous operation near
        /// `followDistance` spacings, a little noise. Without a previous one,
        /// `unplacedFollowDistance` spacings stand in for it.
        static let spacingWeight: CGFloat = 2
        static let followDistance: CGFloat = 1.4
        static let unplacedFollowDistance: CGFloat = 1.5
        static let noise: CGFloat = 0.4
    }
}

/// Map & Operation sizes, defined once. Content-box points unless stated.
enum MapOperationMetric {
    /// The country view fits a sector into this share of the centre backdrop
    /// (`HUDCentreBackdrop`; the demo's 430 x 380 of its 850 disc).
    static let countryViewFitShare = CGSize(width: 430.0 / 850, height: 380.0 / 850)
    static var countryViewFit: CGSize {
        CGSize(width: countryViewFitShare.width * HUDCentreBackdrop.frame.width,
               height: countryViewFitShare.height * HUDCentreBackdrop.frame.height)
    }
    /// World units added around the sector before it is fitted.
    static let countryViewMargin: CGFloat = 24
    /// Points per world unit in the country view.
    static let countryViewScale: ClosedRange<CGFloat> = 1...4.5
    /// Small countries are drawn larger about their centre, up to this factor,
    /// so they read like a sector of this many cells.
    static let enlargementReferenceCells: CGFloat = 40
    static let maximumEnlargement: CGFloat = 5
    /// Operations are kept about this far apart in the country view.
    static let operationSpacing: CGFloat = 96
    /// Row drag (`MapOperationAssignments.dropIntent`): further right than
    /// `branchShift` goes into a branch line; a branch dropped below
    /// `unbranchFraction` of its parent row, or nudged left by `unbranchShift`
    /// in place, comes out below its parent.
    static let branchShift: CGFloat = 22
    static let unbranchShift: CGFloat = 16
    static let unbranchFraction: CGFloat = 0.4

    /// How much larger a sector is drawn in the country view (1 for the sea).
    static func enlargement(of sector: TerraSector) -> CGFloat {
        guard sector.kind == .land else { return 1 }
        return min(maximumEnlargement, max(1, (enlargementReferenceCells / CGFloat(max(1, sector.cellCount))).squareRoot()))
    }

    /// Points per world unit when the enlarged sector is fitted into the country view.
    static func countryViewScale(of sector: TerraSector) -> CGFloat {
        let factor = enlargement(of: sector), fit = countryViewFit
        let width = sector.bounds.width * factor + countryViewMargin, height = sector.bounds.height * factor + countryViewMargin
        return min(countryViewScale.upperBound, max(countryViewScale.lowerBound, min(fit.width / width, fit.height / height)))
    }

    /// `operationSpacing` in world units for operations of this sector.
    static func placementSpacing(in sector: TerraSector) -> CGFloat {
        operationSpacing / (countryViewScale(of: sector) * enlargement(of: sector))
    }
}
