/// The user's optional-behavior switches, read live so a change in the
/// Features tab reaches the next action with no controller rebuild.
///
/// Every closure defaults to the behavior Tiled shipped before the
/// Features tab: expand on title-bar double-click, reflow on with the
/// rightmost survivor, drag-out on, shared-edge resizing on, and fresh
/// canvases in Quarters. Tests override one switch without constructing
/// a settings store.
struct FeaturePolicy {
    var titleBarDoubleClickExpand: () -> Bool
    var reflowEnabled: () -> Bool
    var reflowDirection: () -> ReflowDirection
    var dragOutEnabled: () -> Bool
    var edgeResizeEnabled: () -> Bool
    var defaultLayout: () -> LayoutKind

    init(
        titleBarDoubleClickExpand: @escaping () -> Bool = { true },
        reflowEnabled: @escaping () -> Bool = { true },
        reflowDirection: @escaping () -> ReflowDirection = { .rightmost },
        dragOutEnabled: @escaping () -> Bool = { true },
        edgeResizeEnabled: @escaping () -> Bool = { true },
        defaultLayout: @escaping () -> LayoutKind = { .fresh }
    ) {
        self.titleBarDoubleClickExpand = titleBarDoubleClickExpand
        self.reflowEnabled = reflowEnabled
        self.reflowDirection = reflowDirection
        self.dragOutEnabled = dragOutEnabled
        self.edgeResizeEnabled = edgeResizeEnabled
        self.defaultLayout = defaultLayout
    }
}
