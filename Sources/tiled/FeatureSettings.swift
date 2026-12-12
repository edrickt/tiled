import CoreGraphics

/// One snapshot of the user's optional-behavior switches.
///
/// This is the single default table: `AppSettings` persists it, the
/// Features tab emits a new value after each control, `FeaturePolicy`
/// carries the live read to the engine, and `TilingController` diffs the
/// value it last applied against the new one. A switch added here is
/// visible to every surface at once instead of being defaulted again in
/// each collaborator.
struct FeatureSettings: Equatable {
    /// Whether a title-bar double-click runs the expand toggle and
    /// consumes the click. Off hands the gesture back to the app.
    var titleBarDoubleClickExpand = true
    /// Whether freed cells grow a neighbouring survivor.
    var reflowEnabled = true
    /// Which mergeable survivor wins when both flanks could grow.
    var reflowDirection: ReflowDirection = .rightmost
    /// Whether a title-bar drag past the untile distance releases the slot.
    var dragOutEnabled = true
    /// Whether dragging a shared edge moves the splitters.
    var edgeResizeEnabled = true
    /// The layout a canvas adopts when it is established.
    var defaultLayout: LayoutKind = .fresh
    /// The empty space between tiles, in points; 0 leaves them flush.
    var windowGap: CGFloat = 0

    /// What a fresh install does: the behavior Tiled shipped before the
    /// Features tab, in one table.
    static let defaults = FeatureSettings()

    /// The immediate work a change from `old` to this value requires.
    ///
    /// Reflow, drag-out, edge resizing, and the default layout are read
    /// live at their next use, so only the title-bar tap (armed in the
    /// gateway now) and the tile gap (geometry the canvases on screen
    /// derive from) need a push. The default layout additionally follows
    /// on canvases that never made a choice (see the controller).
    struct ChangePlan: Equatable {
        var armsTitleBarGesture: Bool
        var rederivesGap: Bool
        var adoptsDefaultLayout: Bool
    }

    /// A nil `old` is the first push: arm the gesture unconditionally so
    /// a launch with the setting disabled never installs a consuming tap.
    /// The other two flags are harmless on a first push (the gap scan and
    /// the untouched-canvas adoption both no-op when the world already
    /// agrees), but a canvas established before the first push still
    /// catches up.
    func changePlan(from old: FeatureSettings?) -> ChangePlan {
        guard let old else {
            return ChangePlan(
                armsTitleBarGesture: true,
                rederivesGap: false,
                adoptsDefaultLayout: true)
        }
        return ChangePlan(
            armsTitleBarGesture: titleBarDoubleClickExpand
                != old.titleBarDoubleClickExpand,
            rederivesGap: windowGap != old.windowGap,
            adoptsDefaultLayout: defaultLayout != old.defaultLayout)
    }
}
