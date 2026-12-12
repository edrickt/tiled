import AppKit

/// The Features tab: the optional behaviors that used to be unconditional,
/// plus the one numeric setting, the tile gap.
/// Owns its controls and writes the shared `AppSettings` directly, then
/// emits the resulting `FeatureSettings` snapshot. The shell forwards it
/// so the delegate can push the settings that must land immediately (the
/// title-bar tap, the tile gap, and the default layout of untouched
/// canvases). Every other switch is read live by the engine at its next
/// use.
final class FeaturesTab: NSObject {
    private let settings: AppSettings
    /// Fired with the persisted snapshot after any control commits. The
    /// shell forwards it to the delegate; tests use it to pin that one
    /// write happened and that it carries the control's value.
    var onFeatureChange: ((FeatureSettings) -> Void)?

    private var titleBarCheckbox: NSButton!
    private var dragOutCheckbox: NSButton!
    private var edgeResizeCheckbox: NSButton!
    private var reflowCheckbox: NSButton!
    private var reflowDirectionPopup: NSPopUpButton!
    private var defaultLayoutPopup: NSPopUpButton!
    private var windowGapStepper: NSStepper!
    private var windowGapValueLabel: NSTextField!

    /// First control, for the shell's initial-focus placement.
    var firstControl: NSButton? { titleBarCheckbox }

    init(settings: AppSettings) {
        self.settings = settings
    }

    /// Builds the tab inside a scroll view, matching General: the window's
    /// minimum height and larger accessibility text both exceed this
    /// content at times, and without scrolling the tail clips silently.
    func build(size: NSSize) -> NSView {
        let view = NSView(frame: NSRect(origin: .zero, size: size))
        view.autoresizingMask = [.width, .height]

        let scroll = NSScrollView(frame: view.bounds)
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder

        let stack = TopAnchoredStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 20, right: 24)
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = stack
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            // No bottom constraint (see TopAnchoredStackView).
        ])
        view.addSubview(scroll)

        let intro = NSTextField(wrappingLabelWithString:
            "Turn Tiled's optional behaviors on or off, and set the gap between tiles. "
                + "Changes take effect immediately.")
        intro.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        intro.textColor = .secondaryLabelColor
        stack.addArrangedSubview(intro)

        stack.addArrangedSubview(sectionLabel("Gestures"))

        titleBarCheckbox = checkbox(
            "Double-click a title bar to expand",
            identifier: "feature-titleBarDoubleClick",
            action: #selector(titleBarToggled(_:)))
        titleBarCheckbox.toolTip =
            "Run Tiled's expand toggle when a window's title bar is double-clicked."
        stack.addArrangedSubview(titleBarCheckbox)
        stack.addArrangedSubview(hint(
            "Expands the window to fill the screen, the same as the Expand to Fill Screen shortcut. "
                + "Off hands the double-click back to the app and macOS."))

        dragOutCheckbox = checkbox(
            "Drag a tiled window out of its slot",
            identifier: "feature-dragOut",
            action: #selector(dragOutToggled(_:)))
        dragOutCheckbox.toolTip =
            "Release a tiled window from its slot by dragging its title bar."
        stack.addArrangedSubview(dragOutCheckbox)
        stack.addArrangedSubview(hint(
            "A title-bar drag past the untile distance leaves the window where you drop it. "
                + "Off snaps it back into its slot."))

        edgeResizeCheckbox = checkbox(
            "Resize tiled windows by dragging shared edges",
            identifier: "feature-edgeResize",
            action: #selector(edgeResizeToggled(_:)))
        edgeResizeCheckbox.toolTip = "Drag a shared edge to resize tiled windows."
        stack.addArrangedSubview(edgeResizeCheckbox)
        stack.addArrangedSubview(hint(
            "Dragging a shared edge moves the splitters. "
                + "Off snaps the tiles back to their current split when you release."))

        let divider = NSBox()
        divider.boxType = .separator
        stack.addArrangedSubview(divider)

        stack.addArrangedSubview(sectionLabel("Layout"))

        defaultLayoutPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        defaultLayoutPopup.identifier = NSUserInterfaceItemIdentifier("feature-defaultLayout")
        defaultLayoutPopup.target = self
        defaultLayoutPopup.action = #selector(defaultLayoutChanged(_:))
        defaultLayoutPopup.toolTip = "The layout new canvases start in."
        defaultLayoutPopup.setAccessibilityLabel("Default layout")
        for layout in LayoutKind.allCases {
            defaultLayoutPopup.addItem(withTitle: layout.title)
        }
        stack.addArrangedSubview(popupRow("Default layout", popup: defaultLayoutPopup))
        stack.addArrangedSubview(hint(
            "New canvases start in this layout; canvases already on screen keep theirs. "
                + "Takes effect for new displays and Spaces, and on the next launch."))

        windowGapStepper = NSStepper()
        windowGapStepper.identifier = NSUserInterfaceItemIdentifier("feature-windowGap")
        windowGapStepper.minValue = 0
        windowGapStepper.maxValue = Double(AppSettings.windowGapMaximum)
        windowGapStepper.increment = 1
        windowGapStepper.autorepeat = true
        windowGapStepper.valueWraps = false
        windowGapStepper.target = self
        windowGapStepper.action = #selector(windowGapChanged(_:))
        windowGapStepper.toolTip =
            "Empty space around each tiled window, in points. 0 leaves the tiles flush."
        windowGapStepper.setAccessibilityLabel("Window gap")
        windowGapValueLabel = NSTextField(labelWithString: gapValueText(settings.windowGap))
        windowGapValueLabel.font = .monospacedDigitSystemFont(
            ofSize: NSFont.smallSystemFontSize, weight: .regular)
        // The reading is a status, not a control: it must not squeeze the
        // stepper or be truncated by a narrow window.
        windowGapValueLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        windowGapValueLabel
            .setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        stack.addArrangedSubview(
            stepperRow("Window gap", stepper: windowGapStepper, value: windowGapValueLabel))
        stack.addArrangedSubview(hint(
            "The gap between tiled windows. Each tile keeps half of it from a neighbour "
                + "and all of it from the screen's edge, so the empty space around a tile "
                + "is the same on every side. 0 (the default) leaves the tiles flush. "
                + "Tiles on screen move as you step."))

        reflowCheckbox = checkbox(
            "Grow a neighbouring window into freed space",
            identifier: "feature-reflow",
            action: #selector(reflowToggled(_:)))
        reflowCheckbox.toolTip =
            "Grow a neighbouring window into cells freed by a leaving window."
        stack.addArrangedSubview(reflowCheckbox)
        stack.addArrangedSubview(hint(
            "Off leaves the freed cells empty until you tile a window there. "
                + "Eviction, step-aside, swap, and mirror rules are unchanged."))

        reflowDirectionPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        reflowDirectionPopup.identifier = NSUserInterfaceItemIdentifier(
            "feature-reflowDirection")
        reflowDirectionPopup.target = self
        reflowDirectionPopup.action = #selector(reflowDirectionChanged(_:))
        reflowDirectionPopup.toolTip =
            "Which neighbour wins when both sides could grow."
        reflowDirectionPopup.setAccessibilityLabel("When both sides can grow")
        for direction in ReflowDirection.allCases {
            reflowDirectionPopup.addItem(withTitle: direction.title)
        }
        stack.addArrangedSubview(
            popupRow("When both sides can grow", popup: reflowDirectionPopup))
        stack.addArrangedSubview(hint(
            "The chosen side's window grows into the freed cells."))

        loadValues()
        return view
    }

    /// Re-reads the shared store so the tab cannot show a stale switch
    /// after another surface changed a setting.
    func loadValues() {
        titleBarCheckbox?.state = settings.titleBarDoubleClickExpand ? .on : .off
        dragOutCheckbox?.state = settings.dragOutEnabled ? .on : .off
        edgeResizeCheckbox?.state = settings.edgeResizeEnabled ? .on : .off
        reflowCheckbox?.state = settings.reflowEnabled ? .on : .off
        reflowDirectionPopup?.selectItem(
            at: ReflowDirection.allCases.firstIndex(of: settings.reflowDirection) ?? 0)
        // The direction has no meaning while reflow is off; keep the value
        // for the next time the box is ticked, but leave it unreachable.
        reflowDirectionPopup?.isEnabled = settings.reflowEnabled
        defaultLayoutPopup?.selectItem(
            at: LayoutKind.allCases.firstIndex(of: settings.defaultLayout) ?? 0)
        windowGapStepper?.doubleValue = Double(settings.windowGap)
        windowGapValueLabel?.stringValue = gapValueText(settings.windowGap)
    }

    // MARK: Controls

    private func sectionLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .boldSystemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func hint(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func checkbox(
        _ title: String, identifier: String, action: Selector
    ) -> NSButton {
        let box = NSButton(checkboxWithTitle: title, target: self, action: action)
        box.identifier = NSUserInterfaceItemIdentifier(identifier)
        return box
    }

    private func popupRow(_ title: String, popup: NSPopUpButton) -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 8
        let label = NSTextField(labelWithString: title)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(label)
        row.addArrangedSubview(popup)
        return row
    }

    private func stepperRow(
        _ title: String, stepper: NSStepper, value: NSTextField
    ) -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 8
        let label = NSTextField(labelWithString: title)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(label)
        row.addArrangedSubview(stepper)
        row.addArrangedSubview(value)
        return row
    }

    /// How a gap reads beside the stepper: whole points, since the control
    /// steps in whole points and "4.0 pt" would suggest a precision the
    /// setting does not offer.
    private func gapValueText(_ gap: CGFloat) -> String {
        "\(Int(gap.rounded())) pt"
    }

    // MARK: Actions

    /// The controls write the store first, so the snapshot is exactly
    /// what the engine's live reads will see on the next action.
    private func emitChange() {
        onFeatureChange?(settings.featureSettings)
    }

    @objc private func titleBarToggled(_ sender: NSButton) {
        settings.titleBarDoubleClickExpand = sender.state == .on
        emitChange()
    }

    @objc private func dragOutToggled(_ sender: NSButton) {
        settings.dragOutEnabled = sender.state == .on
        emitChange()
    }

    @objc private func edgeResizeToggled(_ sender: NSButton) {
        settings.edgeResizeEnabled = sender.state == .on
        emitChange()
    }

    @objc private func reflowToggled(_ sender: NSButton) {
        settings.reflowEnabled = sender.state == .on
        reflowDirectionPopup.isEnabled = settings.reflowEnabled
        emitChange()
    }

    @objc private func reflowDirectionChanged(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        guard ReflowDirection.allCases.indices.contains(index) else { return }
        settings.reflowDirection = ReflowDirection.allCases[index]
        emitChange()
    }

    @objc private func defaultLayoutChanged(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        guard LayoutKind.allCases.indices.contains(index) else { return }
        settings.defaultLayout = LayoutKind.allCases[index]
        emitChange()
    }

    @objc private func windowGapChanged(_ sender: NSStepper) {
        // The store clamps to the supported range; read it back so the
        // field can never show a value the tiles will not use.
        let value = sender.doubleValue.rounded()
        settings.windowGap = CGFloat(value)
        sender.doubleValue = Double(settings.windowGap)
        windowGapValueLabel.stringValue = gapValueText(settings.windowGap)
        emitChange()
    }
}
