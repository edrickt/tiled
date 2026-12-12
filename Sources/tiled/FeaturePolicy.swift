import CoreGraphics

/// The user's optional-behavior switches, read live so a change in the
/// Features tab reaches the next action with no controller rebuild.
///
/// Every closure defaults from the one `FeatureSettings.defaults` table:
/// expand on title-bar double-click, reflow on with the rightmost
/// survivor, drag-out on, shared-edge resizing on, fresh canvases in
/// Quarters, and no tile gap. Tests override one switch without
/// constructing a settings store.
struct FeaturePolicy {
    var titleBarDoubleClickExpand: () -> Bool
    var reflowEnabled: () -> Bool
    var reflowDirection: () -> ReflowDirection
    var dragOutEnabled: () -> Bool
    var edgeResizeEnabled: () -> Bool
    var defaultLayout: () -> LayoutKind
    /// The empty space between tiles, in points; 0 leaves them flush.
    var windowGap: () -> CGFloat

    init(
        titleBarDoubleClickExpand: @escaping () -> Bool = {
            FeatureSettings.defaults.titleBarDoubleClickExpand
        },
        reflowEnabled: @escaping () -> Bool = {
            FeatureSettings.defaults.reflowEnabled
        },
        reflowDirection: @escaping () -> ReflowDirection = {
            FeatureSettings.defaults.reflowDirection
        },
        dragOutEnabled: @escaping () -> Bool = {
            FeatureSettings.defaults.dragOutEnabled
        },
        edgeResizeEnabled: @escaping () -> Bool = {
            FeatureSettings.defaults.edgeResizeEnabled
        },
        defaultLayout: @escaping () -> LayoutKind = {
            FeatureSettings.defaults.defaultLayout
        },
        windowGap: @escaping () -> CGFloat = {
            FeatureSettings.defaults.windowGap
        }
    ) {
        self.titleBarDoubleClickExpand = titleBarDoubleClickExpand
        self.reflowEnabled = reflowEnabled
        self.reflowDirection = reflowDirection
        self.dragOutEnabled = dragOutEnabled
        self.edgeResizeEnabled = edgeResizeEnabled
        self.defaultLayout = defaultLayout
        self.windowGap = windowGap
    }

    /// One production wiring from the persisted settings. The closures stay
    /// live, so a Features change reaches the next read without rebuilding
    /// the controller; the closure table and its fallbacks live here rather
    /// than in `AppDelegate`, where a swapped pair used to be invisible.
    init(settings: AppSettings) {
        self.init(
            titleBarDoubleClickExpand: { settings.titleBarDoubleClickExpand },
            reflowEnabled: { settings.reflowEnabled },
            reflowDirection: { settings.reflowDirection },
            dragOutEnabled: { settings.dragOutEnabled },
            edgeResizeEnabled: { settings.edgeResizeEnabled },
            defaultLayout: { settings.defaultLayout },
            windowGap: { settings.windowGap })
    }

    /// The policy's current values as one value, for the controller's
    /// change plan. Production reads the same live store a Features push
    /// just wrote, so the snapshot and the engine agree.
    func snapshot() -> FeatureSettings {
        FeatureSettings(
            titleBarDoubleClickExpand: titleBarDoubleClickExpand(),
            reflowEnabled: reflowEnabled(),
            reflowDirection: reflowDirection(),
            dragOutEnabled: dragOutEnabled(),
            edgeResizeEnabled: edgeResizeEnabled(),
            defaultLayout: defaultLayout(),
            windowGap: windowGap())
    }
}
