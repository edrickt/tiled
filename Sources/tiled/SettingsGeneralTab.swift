import AppKit
import ServiceManagement

/// What the "Launch at login" row shows for one `SMAppService` status.
/// The system can leave a registered login item in `.requiresApproval`
/// (the user must allow it in Login Items): that is not off, and calling
/// `register()` again throws rather than approving it, so the row says
/// what is actually happening instead of reading as disabled.
enum LaunchAtLoginPresentation: Equatable {
    case enabled
    case awaitingApproval
    case off

    static func make(status: SMAppService.Status) -> Self {
        switch status {
        case .enabled: return .enabled
        case .requiresApproval: return .awaitingApproval
        case .notRegistered, .notFound: return .off
        @unknown default: return .off
        }
    }

    /// Both a live item and one awaiting approval are checked: neither
    /// means "not registered", and an unchecked box would invite the
    /// user to press it again.
    var isChecked: Bool { self != .off }

    /// nil unless the system is waiting on the user's approval.
    var approvalExplanation: String? {
        guard self == .awaitingApproval else { return nil }
        return "Launch at login is waiting for approval: allow Tiled in "
            + "System Settings → General → Login Items."
    }
}

/// What one click on the Launch at login row does. Registering while the
/// system waits for approval throws instead of approving the item, so that
/// direction is blocked; unregistering is how the user turns the item off,
/// and it must stay reachable from the awaiting-approval row.
enum LaunchAtLoginAction: Equatable {
    case register
    case unregister
    case blockedByApproval

    static func make(
        presentation: LaunchAtLoginPresentation, enable: Bool
    ) -> Self {
        if enable, presentation == .awaitingApproval { return .blockedByApproval }
        return enable ? .register : .unregister
    }
}

/// The General tab: two checkboxes plus the guide re-entry.
///
/// Owns its controls and their actions; the shell reads `firstControl`
/// for initial-focus placement and refreshes values via `loadValues`.
/// `onHideIconChange` fires when the toggle commits so the delegate can
/// remove/restore the status item immediately.
final class GeneralTab: NSObject {
    private let settings: AppSettings
    var onHideIconChange: ((Bool) -> Void)?
    /// Reopens the Welcome tab (the General tab's "Show Tiled Guide"
    /// button). The shell owns tab switching.
    var onShowGuide: (() -> Void)?
    /// Live display label of the Settings fallback hotkey, so the
    /// hide-icon confirm can name the user's current binding and only
    /// when it is registered. nil means there is no live recovery combo:
    /// the action is disabled, its registration failed, or hotkeys have
    /// not started, so the dialog must offer relaunch only while
    /// removing the last visible handle to the app.
    var settingsHotkeyLabelProvider: (() -> String?)?
    /// Live Accessibility trust probe, injected by the shell: with the
    /// menu-bar icon hidden this tab is the app's only visible surface,
    /// so permission loss must be legible here.
    var isTrustedProvider: (() -> Bool)?
    /// Opens the Accessibility permission pane.
    var onOpenAccessibilitySettings: (() -> Void)?

    private var launchAtLoginCheckbox: NSButton!
    private var hideIconCheckbox: NSButton!
    private var permissionRow: NSStackView!
    private var loginFailureLabel: NSTextField!
    /// Last probed trust state, so a visible permission-row flip can be
    /// announced instead of being a silent layout jump.
    private var lastKnownTrusted: Bool?
    /// Test seam: receives the permission-flip sentence the row announces.
    var onAnnouncement: ((String) -> Void)?

    /// First control, for the shell's initial-focus placement.
    var firstControl: NSButton? { launchAtLoginCheckbox }

    init(settings: AppSettings) {
        self.settings = settings
    }

    /// Builds the tab inside a scroll view: the window's own minimum
    /// size (400×300) is smaller than this content, and larger
    /// accessibility text grows it further; without scrolling the tail
    /// clips silently.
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
            // No bottom constraint: a bottom pin (even >=) forces the
            // stack to stretch to the viewport and NSStackView's
            // gravityAreas pins the last views to the bottom edge. The
            // flipped document view keeps short content at the top.
        ])
        view.addSubview(scroll)

        // Permission warning: first in the stack so an untrusted install
        // leads with the reason every hotkey press does nothing. Hidden
        // when trusted (loadValues toggles it).
        permissionRow = NSStackView()
        permissionRow.orientation = .horizontal
        permissionRow.spacing = 12
        permissionRow.alignment = .firstBaseline
        let warningText = NSTextField(wrappingLabelWithString:
            "Tiled can't see or move windows: Accessibility permission is off.")
        warningText.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        warningText.textColor = .labelColor
        // The label wraps; the button never shrinks. Without this the
        // row's single-line intrinsic width overflows the inset area and
        // shoves the button against the window edge.
        warningText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        permissionRow.addArrangedSubview(warningText)
        let grantButton = NSButton(
            title: "Open Accessibility Settings", target: self, action: #selector(grantPermissionTapped(_:)))
        grantButton.bezelStyle = .rounded
        grantButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        permissionRow.addArrangedSubview(grantButton)
        permissionRow.isHidden = true
        stack.addArrangedSubview(permissionRow)
        // Cap the row to the inset content width (leading comes from the
        // stack's .leading alignment): the button holds the 24pt inset at
        // any window width instead of riding on the label's intrinsic
        // single-line width. Activated after the row joins the stack, since
        // constraints need a common ancestor.
        permissionRow.trailingAnchor.constraint(
            equalTo: stack.trailingAnchor, constant: -24).isActive = true

        launchAtLoginCheckbox = NSButton(
            checkboxWithTitle: "Launch at login",
            target: self, action: #selector(launchAtLoginToggled(_:)))
        launchAtLoginCheckbox.toolTip = "Start Tiled automatically when you log in."
        stack.addArrangedSubview(launchAtLoginCheckbox)

        // Inline failure explanation: when SMAppService throws (e.g. a
        // raw `swift run` binary), the checkbox reverts; this label says
        // why, so the toggle never silently "doesn't work".
        loginFailureLabel = NSTextField(wrappingLabelWithString: "")
        loginFailureLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        loginFailureLabel.textColor = .secondaryLabelColor
        loginFailureLabel.isHidden = true
        stack.addArrangedSubview(loginFailureLabel)

        hideIconCheckbox = NSButton(
            checkboxWithTitle: "Hide menu bar icon",
            target: self, action: #selector(hideIconToggled(_:)))
        hideIconCheckbox.toolTip =
            "The icon disappears immediately; use the Open Settings shortcut "
            + "(when enabled and registered) or quit and reopen Tiled to get back."
        stack.addArrangedSubview(hideIconCheckbox)

        // Recovery consequence sits with its checkbox, not below the
        // guide: proximity groups it with the control it explains,
        // instead of orphaning it a divider and a section away.
        let hint = NSTextField(wrappingLabelWithString:
            "When the icon is hidden, use the Open Settings shortcut "
            + "(when enabled and registered) or quit and reopen Tiled to get back here; "
            + "Settings opens automatically. Hiding asks first, so this never happens by accident.")
        hint.textColor = .secondaryLabelColor
        hint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        stack.addArrangedSubview(hint)

        let divider = NSBox()
        divider.boxType = .separator
        stack.addArrangedSubview(divider)

        let guideLabel = NSTextField(labelWithString: "First-run guide")
        guideLabel.font = .boldSystemFont(ofSize: NSFont.smallSystemFontSize)
        guideLabel.textColor = .secondaryLabelColor
        stack.addArrangedSubview(guideLabel)

        let guideRow = NSStackView()
        guideRow.orientation = .horizontal
        guideRow.spacing = 12
        let guideText = NSTextField(wrappingLabelWithString:
            "Replay the three-step introduction with the tile preview.")
        guideText.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        guideText.textColor = .secondaryLabelColor
        guideRow.addArrangedSubview(guideText)
        let guideButton = NSButton(
            title: "Show Tiled Guide", target: self, action: #selector(showGuideTapped(_:)))
        guideButton.bezelStyle = .rounded
        guideButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        guideRow.addArrangedSubview(guideButton)
        stack.addArrangedSubview(guideRow)
        // Same cap as the permission row: button holds the inset.
        guideText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        guideRow.trailingAnchor.constraint(
            equalTo: stack.trailingAnchor, constant: -24).isActive = true

        return view
    }

    func loadValues() {
        refreshLaunchAtLoginState()
        hideIconCheckbox?.state = settings.hideMenuBarIcon ? .on : .off
        refreshPermissionState()
    }

    /// Re-reads the live `SMAppService` status: the checkbox never decides
    /// this from a cached "enabled" answer, and `.requiresApproval` gets its
    /// own checked state plus the explanation of what the user must do.
    private func refreshLaunchAtLoginState() {
        let presentation = LaunchAtLoginPresentation.make(
            status: SMAppService.mainApp.status)
        launchAtLoginCheckbox?.state = presentation.isChecked ? .on : .off
        if let explanation = presentation.approvalExplanation {
            loginFailureLabel?.stringValue = explanation
            loginFailureLabel?.isHidden = false
        } else {
            loginFailureLabel?.isHidden = true
        }
    }

    /// Re-probes trust so the permission row tracks reality without
    /// waiting for the next show(); the shell's permission poll calls
    /// this when trust may have flipped. `announce: false` still updates
    /// the row and the remembered trust, but stays silent: the shell asks
    /// the tabs the user cannot see to refresh quietly.
    func refreshPermissionState(announce: Bool = true) {
        let trusted = isTrustedProvider?() ?? true
        permissionRow?.isHidden = trusted
        // Only a visible-state flip is announced; the first probe just
        // sets the baseline. Post against the row itself; announcements
        // for non-visible elements are dropped by the system anyway.
        if let previous = lastKnownTrusted, previous != trusted {
            let sentence = trusted
                ? "Accessibility permission granted; tiled can see and move windows now."
                : "Tiled can't see or move windows: Accessibility permission is off."
            if announce {
                onAnnouncement?(sentence)
                if let row = permissionRow {
                    NSAccessibility.post(
                        element: row,
                        notification: .announcementRequested,
                        userInfo: [
                            .announcement: sentence,
                            .priority: NSAccessibilityPriorityLevel.high.rawValue,
                        ])
                }
            }
        }
        lastKnownTrusted = trusted
    }

    @objc private func grantPermissionTapped(_ sender: NSButton) {
        onOpenAccessibilitySettings?()
    }

    @objc private func showGuideTapped(_ sender: NSButton) {
        onShowGuide?()
    }

    @objc private func launchAtLoginToggled(_ sender: NSButton) {
        let enable = sender.state == .on
        let presentation = LaunchAtLoginPresentation.make(
            status: SMAppService.mainApp.status)
        if LaunchAtLoginAction.make(
            presentation: presentation, enable: enable) == .blockedByApproval
        {
            // The item exists; the system is waiting for the user to allow
            // it in Login Items. register() throws in this state and would
            // hide the real step behind a bundle-error message, so the row
            // stays checked and points at the approval instead. Turning it
            // off is not blocked: unregister withdraws the item.
            sender.state = .on
            refreshLaunchAtLoginState()
            return
        }
        do {
            if enable {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshLaunchAtLoginState()
        } catch {
            // SMAppService can fail outside a properly bundled app (e.g. a
            // raw `swift run` binary); say why inline, not only in the log.
            NSLog("Tiled: Launch at Login %@ failed: %@", enable ? "enable" : "disable", "\(error)")
            sender.state = enable ? .off : .on
            loginFailureLabel.stringValue =
                "Launch at login couldn't be \(enable ? "enabled" : "disabled"): " +
                "Tiled must be running as an installed app bundle for it to work."
            loginFailureLabel.isHidden = false
        }
    }

    /// The hide-icon confirm's recovery sentence. A live shortcut is named
    /// exactly; without one the dialog offers only the relaunch path, so
    /// hiding the icon never promises a keypress that does nothing.
    static func hideIconRecoverySentence(settingsLabel: String?) -> String {
        if let settingsLabel {
            return "To get back, press \(settingsLabel) anywhere or quit and reopen Tiled; "
                + "Settings opens automatically."
        }
        return "To get back, quit and reopen Tiled; Settings opens automatically. "
            + "(The Open Settings shortcut is disabled or unavailable.)"
    }

    /// The sentence the hide-icon confirm will show, read through the
    /// live provider now. Internal so the wiring is testable without
    /// presenting the modal alert or hiding the real icon.
    var hideIconRecoveryText: String {
        Self.hideIconRecoverySentence(settingsLabel: settingsHotkeyLabelProvider?())
    }

    @objc private func hideIconToggled(_ sender: NSButton) {
        let hidden = sender.state == .on
        if hidden {
            // Hiding removes the only visible handle to the app (including
            // Quit), so the recovery sentence names the Settings combo
            // only when it is actually registered; otherwise it offers the
            // relaunch path alone.
            let recovery = hideIconRecoveryText
            let alert = NSAlert()
            alert.messageText = "Hide the menu bar icon?"
            alert.informativeText =
                "The icon disappears immediately. \(recovery)"
            alert.addButton(withTitle: "Hide Icon")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else {
                sender.state = .off
                return
            }
        }
        settings.hideMenuBarIcon = hidden
        onHideIconChange?(hidden)
    }
}
