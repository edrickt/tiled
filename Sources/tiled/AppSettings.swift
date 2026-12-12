import Foundation

/// App-level settings backed by UserDefaults. Reference type over an
/// injected defaults suite so tests can use an isolated suite.
final class AppSettings {
    private let defaults: UserDefaults
    private static let hideIconKey = "hideMenuBarIcon"
    private static let welcomeKey = "didDismissWelcome"
    private static let titleBarDoubleClickKey = "titleBarDoubleClickExpand"
    private static let reflowKey = "reflowEnabled"
    private static let reflowDirectionKey = "reflowDirection"
    private static let dragOutKey = "dragOutEnabled"
    private static let edgeResizeKey = "edgeResizeEnabled"
    private static let defaultLayoutKey = "defaultLayout"
    private static let windowGapKey = "windowGap"

    /// The widest tile gap the app offers, in points. Stored values are
    /// clamped to it, so a hand-edited defaults file can neither open a gap
    /// wider than any tile nor derive a degenerate rect.
    static let windowGapMaximum: CGFloat = 24

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// An on-by-default flag cannot use `bool(forKey:)` alone: an absent
    /// key reads false, which would silently turn every new feature off
    /// on an install that never visited the tab.
    private func flag(_ key: String, defaultValue: Bool) -> Bool {
        defaults.object(forKey: key) == nil
            ? defaultValue
            : defaults.bool(forKey: key)
    }

    /// When true the status item is removed; a fresh launch auto-opens
    /// Settings so the user always has a way back in (relaunch recovery).
    var hideMenuBarIcon: Bool {
        get { defaults.bool(forKey: Self.hideIconKey) }
        set { defaults.set(newValue, forKey: Self.hideIconKey) }
    }

    /// The first-run Welcome tab, dismissed for good via its button.
    var didDismissWelcome: Bool {
        get { defaults.bool(forKey: Self.welcomeKey) }
        set { defaults.set(newValue, forKey: Self.welcomeKey) }
    }

    /// The one snapshot every production surface reads. The individual
    /// properties below are the persisted fields; this is their value.
    var featureSettings: FeatureSettings {
        get {
            FeatureSettings(
                titleBarDoubleClickExpand: titleBarDoubleClickExpand,
                reflowEnabled: reflowEnabled,
                reflowDirection: reflowDirection,
                dragOutEnabled: dragOutEnabled,
                edgeResizeEnabled: edgeResizeEnabled,
                defaultLayout: defaultLayout,
                windowGap: windowGap)
        }
        set {
            titleBarDoubleClickExpand = newValue.titleBarDoubleClickExpand
            reflowEnabled = newValue.reflowEnabled
            reflowDirection = newValue.reflowDirection
            dragOutEnabled = newValue.dragOutEnabled
            edgeResizeEnabled = newValue.edgeResizeEnabled
            defaultLayout = newValue.defaultLayout
            windowGap = newValue.windowGap
        }
    }

    /// Whether a title-bar double-click runs Tiled's expand toggle and
    /// consumes the click. Off hands the gesture back to the app and
    /// macOS; the Expand hotkey is unaffected.
    var titleBarDoubleClickExpand: Bool {
        get {
            flag(
                Self.titleBarDoubleClickKey,
                defaultValue: FeatureSettings.defaults.titleBarDoubleClickExpand)
        }
        set { defaults.set(newValue, forKey: Self.titleBarDoubleClickKey) }
    }

    /// Whether freed cells grow a neighbouring survivor. Off leaves the
    /// cells empty; eviction and re-house rules are unchanged.
    var reflowEnabled: Bool {
        get {
            flag(
                Self.reflowKey,
                defaultValue: FeatureSettings.defaults.reflowEnabled)
        }
        set { defaults.set(newValue, forKey: Self.reflowKey) }
    }

    /// Which mergeable survivor wins when both flanks could grow into the
    /// freed cells. An unknown persisted value falls back to today's
    /// rightmost rule.
    var reflowDirection: ReflowDirection {
        get {
            guard let raw = defaults.string(forKey: Self.reflowDirectionKey)
            else { return FeatureSettings.defaults.reflowDirection }
            return ReflowDirection(rawValue: raw)
                ?? FeatureSettings.defaults.reflowDirection
        }
        set { defaults.set(newValue.rawValue, forKey: Self.reflowDirectionKey) }
    }

    /// Whether a title-bar drag past the untile distance releases the
    /// slot. Off snaps every title-bar drag back into its slot.
    var dragOutEnabled: Bool {
        get {
            flag(
                Self.dragOutKey,
                defaultValue: FeatureSettings.defaults.dragOutEnabled)
        }
        set { defaults.set(newValue, forKey: Self.dragOutKey) }
    }

    /// Whether dragging a shared edge moves the splitters. Off still
    /// reasserts on release, so the stored splits win and the dragged
    /// window snaps back.
    var edgeResizeEnabled: Bool {
        get {
            flag(
                Self.edgeResizeKey,
                defaultValue: FeatureSettings.defaults.edgeResizeEnabled)
        }
        set { defaults.set(newValue, forKey: Self.edgeResizeKey) }
    }

    /// The layout a canvas adopts when it is established. A canvas the
    /// user filled or switched keeps its stored layout; an untouched one
    /// follows a changed default (the controller's change plan adopts it).
    /// The next launch clears the in-memory canvas table, so every canvas
    /// starts here again.
    var defaultLayout: LayoutKind {
        get {
            guard let raw = defaults.string(forKey: Self.defaultLayoutKey)
            else { return FeatureSettings.defaults.defaultLayout }
            return LayoutKind(rawValue: raw)
                ?? FeatureSettings.defaults.defaultLayout
        }
        set { defaults.set(newValue.rawValue, forKey: Self.defaultLayoutKey) }
    }

    /// How much empty space separates tiled windows, in points. Every tile
    /// keeps the same `gap` on every side: half of it towards the splitter
    /// it shares with a neighbour, so the two of them sit `gap` apart, and
    /// the whole of it towards a screen edge, so a tile beside the screen
    /// is exactly as far from it as it is from its neighbour.
    /// Zero keeps the tiles flush, which is what Tiled shipped before the
    /// setting existed. A value outside the supported range, or one that is
    /// not a number at all, reads as no gap rather than a rect nothing can
    /// derive.
    var windowGap: CGFloat {
        get {
            guard defaults.object(forKey: Self.windowGapKey) != nil
            else { return FeatureSettings.defaults.windowGap }
            return Self.clampedGap(CGFloat(defaults.double(forKey: Self.windowGapKey)))
        }
        set { defaults.set(Double(Self.clampedGap(newValue)), forKey: Self.windowGapKey) }
    }

    /// Clamps a gap to `0...windowGapMaximum`. Non-finite input becomes no
    /// gap: a NaN written by a corrupt store would otherwise poison every
    /// rect derived on the canvas.
    private static func clampedGap(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), windowGapMaximum)
    }
}
