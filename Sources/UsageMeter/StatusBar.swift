import AppKit
import Combine
import SwiftUI

/// The menu bar item and its popover. The icon is the suite's gauge mark (a template image from
/// scripts/make-icon.mjs). When any tracked limit is low or exhausted it shows ▲ or a red ✕,
/// optionally paired with the lowest remaining percentage.
final class StatusBarController: NSObject, NSPopoverDelegate {
    private let store: Store
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private var cancellables = Set<AnyCancellable>()

    init(store: Store) {
        self.store = store
        super.init()

        let maxHeight = min(680, (NSScreen.main?.visibleFrame.height ?? 800) - 90)
        let host = NSHostingController(rootView: RootView(store: store, maxHeight: maxHeight))
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        popover.behavior = .transient
        popover.animates = false
        popover.appearance = NSAppearance(named: .darkAqua)
        popover.delegate = self

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(toggle)
            button.imagePosition = .imageLeading
        }

        store.$snapshot
            .combineLatest(store.$showMenuBarPercent, store.$config)
            .receive(on: RunLoop.main)
            .sink { [weak self] snap, showPercent, config in
                self?.updateButton(snap, showPercent: showPercent, warnBelow: config.warnRemainingPercent)
            }
            .store(in: &cancellables)
    }

    private func updateButton(_ snap: UsageSnapshot, showPercent: Bool, warnBelow: Double) {
        guard let button = statusItem.button else { return }
        let image = Self.mark
        image?.isTemplate = true
        button.image = image

        let worst = snap.worstHealth(warnBelow: warnBelow)
        let lowest = snap.lowestRemainingPercent
        let percentFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)

        switch worst {
        case .failing:
            let text = showPercent ? "✕ \(lowest ?? 0)%" : "✕"
            button.attributedTitle = NSAttributedString(string: text, attributes: [
                .foregroundColor: Theme.nsDanger,
                .font: showPercent ? percentFont : NSFont.systemFont(ofSize: 9, weight: .bold),
                .baselineOffset: showPercent ? 0 : 1,
            ])
        case .warn:
            let text = showPercent ? "▲ \(lowest ?? 0)%" : "▲"
            button.attributedTitle = NSAttributedString(string: text, attributes: [
                .foregroundColor: NSColor.labelColor,
                .font: showPercent ? percentFont : NSFont.systemFont(ofSize: 7.5),
                .baselineOffset: showPercent ? 0 : 1.5,
            ])
        default:
            if showPercent, let lowest {
                button.attributedTitle = NSAttributedString(string: "\(lowest)%", attributes: [
                    .foregroundColor: NSColor.labelColor,
                    .font: percentFont,
                ])
            } else {
                button.attributedTitle = NSAttributedString(string: "")
            }
        }

        let summary = snap.sections.compactMap { section -> String? in
            guard let pct = section.bindingRemainingPercent else { return nil }
            return "\(section.provider.displayName) \(pct)%"
        }
        button.toolTip = summary.isEmpty ? "Usage Meter" : "Usage Meter — " + summary.joined(separator: ", ")
    }

    private static let mark: NSImage? = Bundle.main.image(forResource: "menubarTemplate")
        ?? NSImage(systemSymbolName: "gauge.with.needle", accessibilityDescription: "Usage Meter")

    @objc func toggle() {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            show()
        }
    }

    func show() {
        guard let button = statusItem.button else { return }
        store.isOpen = true
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        paintPopoverFrame()
        popover.contentViewController?.view.window?.makeKey()
    }

    /// The popover's own frame (its border and arrow) is a grey material. A black view under the
    /// content makes the whole popover the suite's black page.
    private func paintPopoverFrame() {
        guard let content = popover.contentViewController?.view.window?.contentView,
              let frame = content.superview,
              !frame.subviews.contains(where: { $0.identifier == Self.backdropID })
        else { return }
        let backdrop = NSView(frame: frame.bounds)
        backdrop.identifier = Self.backdropID
        backdrop.wantsLayer = true
        backdrop.layer?.backgroundColor = Theme.nsBg.cgColor
        backdrop.autoresizingMask = [.width, .height]
        frame.addSubview(backdrop, positioned: .below, relativeTo: content)
    }

    private static let backdropID = NSUserInterfaceItemIdentifier("usagemeter.backdrop")

    func popoverDidClose(_ notification: Notification) {
        store.isOpen = false
    }
}
