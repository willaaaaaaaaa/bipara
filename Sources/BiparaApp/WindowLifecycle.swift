import AppKit
import Combine
import SwiftUI

struct WindowLifecycle: NSViewRepresentable {
    let runtime: AppRuntime
    let settings: Bool

    final class Host: NSView {
        var connect: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { connect?(window) }
        }
    }

    final class Coordinator: NSObject, NSWindowDelegate, NSToolbarDelegate {
        private static let settingsToolbarIdentifier = NSToolbar.Identifier("BiparaSettingsToolbar")
        private static let settingsTabIdentifiers = SettingsTab.allCases.map(\.toolbarIdentifier)

        let runtime: AppRuntime
        let settings: Bool
        weak var original: (any NSWindowDelegate)?
        @MainActor weak var window: NSWindow?
        var approved = false
        var reviewing = false
        @MainActor private var cancellables: Set<AnyCancellable> = []

        init(_ parent: WindowLifecycle) {
            runtime = parent.runtime
            settings = parent.settings
        }

        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || (original?.responds(to: selector) ?? false)
        }

        override func forwardingTarget(for selector: Selector!) -> Any? { original }

        func windowDidBecomeKey(_ notification: Notification) {
            runtime.focusedWindowRole = settings ? "settings" : "reader"
            original?.windowDidBecomeKey?(notification)
        }

        func windowDidResignKey(_ notification: Notification) {
            if runtime.focusedWindowRole == (settings ? "settings" : "reader") {
                runtime.focusedWindowRole = nil
            }
            original?.windowDidResignKey?(notification)
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            if approved {
                approved = false
                guard settings ? !runtime.settings.hasDraftChanges : runtime.canCloseReadingWindow else { return false }
                return original?.windowShouldClose?(sender) ?? true
            }
            guard !reviewing else { return false }
            reviewing = true
            Task {
                let canClose = settings ? await runtime.closeSettings() : await runtime.closeAll()
                reviewing = false
                if canClose {
                    approved = true
                    sender.performClose(nil)
                }
            }
            return false
        }

        @MainActor
        func configureSettingsToolbar(on targetWindow: NSWindow) {
            window = targetWindow
            let toolbar = NSToolbar(identifier: Self.settingsToolbarIdentifier)
            toolbar.delegate = self
            toolbar.displayMode = .iconAndLabel
            toolbar.allowsUserCustomization = false
            toolbar.autosavesConfiguration = false
            toolbar.selectedItemIdentifier = runtime.selectedSettingsTab.toolbarIdentifier
            targetWindow.toolbar = toolbar
            targetWindow.toolbarStyle = .preference

            cancellables.removeAll()
            runtime.$selectedSettingsTab
                .sink { [weak self] tab in
                    guard let self else { return }
                    let identifier = tab.toolbarIdentifier
                    if self.window?.toolbar?.selectedItemIdentifier != identifier {
                        self.window?.toolbar?.selectedItemIdentifier = identifier
                    }
                }
                .store(in: &cancellables)
        }

        @MainActor
        func updateToolbarLocalization(language: InterfaceLanguage) {
            for item in window?.toolbar?.items ?? [] {
                if let tab = SettingsTab(toolbarIdentifier: item.itemIdentifier) {
                    configureToolbarItem(item, for: tab, language: language)
                }
            }
        }

        func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            Self.settingsTabIdentifiers
        }

        func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            Self.settingsTabIdentifiers
        }

        func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            Self.settingsTabIdentifiers
        }

        func toolbar(
            _ toolbar: NSToolbar,
            itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
            willBeInsertedIntoToolbar flag: Bool
        ) -> NSToolbarItem? {
            guard let tab = SettingsTab(toolbarIdentifier: itemIdentifier) else { return nil }
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            configureToolbarItem(item, for: tab, language: runtime.settings.record.interfaceLanguage)
            item.target = self
            item.action = #selector(handleToolbarTabSelection(_:))
            return item
        }

        @MainActor
        @objc private func handleToolbarTabSelection(_ sender: NSToolbarItem) {
            guard let tab = SettingsTab(toolbarIdentifier: sender.itemIdentifier) else { return }
            _ = runtime.selectSettingsTab(tab)
            window?.toolbar?.selectedItemIdentifier = runtime.selectedSettingsTab.toolbarIdentifier
        }

        @MainActor
        private func configureToolbarItem(_ item: NSToolbarItem, for tab: SettingsTab, language: InterfaceLanguage) {
            let label = AppLocalization.text(tab.titleKey, language: language)
            item.label = label
            item.paletteLabel = label
            item.toolTip = label
            item.image = NSImage(systemSymbolName: tab.symbolName, accessibilityDescription: label)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Host {
        let host = Host()
        host.connect = { [weak coordinator = context.coordinator] window in
            guard let coordinator else { return }
            if window.delegate !== coordinator {
                coordinator.original = window.delegate
                window.delegate = coordinator
                if window.isKeyWindow {
                    coordinator.runtime.focusedWindowRole = coordinator.settings ? "settings" : "reader"
                }
                func removeDuplicateCloseShortcut(_ menu: NSMenu?) {
                    for item in menu?.items ?? [] {
                        if item.action == #selector(NSWindow.performClose(_:)), item.keyEquivalent == "w" {
                            item.keyEquivalent = ""
                        }
                        removeDuplicateCloseShortcut(item.submenu)
                    }
                }
                removeDuplicateCloseShortcut(NSApp.mainMenu)
                window.setAccessibilityIdentifier(settings ? "Bipara.Settings" : "Bipara.Main")
                if !settings { window.backgroundColor = .textBackgroundColor }
                if settings {
                    coordinator.configureSettingsToolbar(on: window)
                    runtime.applyLocalizedChrome()
                }
            } else if settings, window.toolbar == nil {
                coordinator.configureSettingsToolbar(on: window)
                runtime.applyLocalizedChrome()
            }
        }
        return host
    }

    func updateNSView(_ view: Host, context: Context) {}
}
