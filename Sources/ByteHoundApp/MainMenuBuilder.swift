import AppKit
import ByteHoundCore

@MainActor
enum MainMenuBuilder {
    static func build(delegate: AppDelegate) -> NSMenu {
        let mainMenu = NSMenu()

        // App Menu
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: L10n.tr("menu.help.about"), action: #selector(AppDelegate.showAbout), keyEquivalent: "")
        appMenu.addItem(.separator())
        let prefs = NSMenuItem(title: L10n.tr("menu.edit.configure"), action: #selector(AppDelegate.showConfiguration), keyEquivalent: ",")
        appMenu.addItem(prefs)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide \(L10n.tr("app.name"))", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit \(L10n.tr("app.name"))", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // File Menu
        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: L10n.tr("menu.file"))
        fileMenu.addItem(withTitle: L10n.tr("menu.file.new"), action: #selector(AppDelegate.showStartDialog), keyEquivalent: "n")
        fileMenu.addItem(withTitle: L10n.tr("menu.file.open_snapshot"), action: #selector(AppDelegate.openSnapshotPanel), keyEquivalent: "o")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: L10n.tr("menu.file.export"), action: #selector(MainWindowController.actionExport), keyEquivalent: "e")
        fileMenu.addItem(withTitle: L10n.tr("menu.file.save_snapshot"), action: #selector(MainWindowController.actionSaveSnapshot), keyEquivalent: "s")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: L10n.tr("menu.file.close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)

        // Edit Menu
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: L10n.tr("menu.edit"))
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: L10n.tr("menu.edit.focus_filter"), action: #selector(MainWindowController.actionFocusFilter), keyEquivalent: "l")
        let clearTags = NSMenuItem(title: L10n.tr("menu.edit.clear_tags"), action: #selector(MainWindowController.actionClearTagsInView), keyEquivalent: "0")
        clearTags.keyEquivalentModifierMask = [.control]
        editMenu.addItem(clearTags)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: L10n.tr("menu.edit.configure"), action: #selector(AppDelegate.showConfiguration), keyEquivalent: ",")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // View Menu
        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: L10n.tr("menu.view"))
        viewMenu.addItem(withTitle: L10n.tr("menu.view.back"), action: #selector(MainWindowController.actionBack), keyEquivalent: "[")
        viewMenu.addItem(withTitle: L10n.tr("menu.view.forward"), action: #selector(MainWindowController.actionForward), keyEquivalent: "]")
        viewMenu.addItem(withTitle: L10n.tr("menu.view.up"), action: #selector(MainWindowController.actionUp), keyEquivalent: "")
        viewMenu.addItem(withTitle: L10n.tr("menu.view.home"), action: #selector(MainWindowController.actionHome), keyEquivalent: "")
        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: L10n.tr("menu.view.less_detail"), action: #selector(MainWindowController.actionLessDetail), keyEquivalent: "-")
        viewMenu.addItem(withTitle: L10n.tr("menu.view.more_detail"), action: #selector(MainWindowController.actionMoreDetail), keyEquivalent: "+")
        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: L10n.tr("menu.view.file_classes"), action: #selector(MainWindowController.actionToggleFileClasses), keyEquivalent: "t")
        viewMenu.addItem(withTitle: L10n.tr("menu.view.free_space"), action: #selector(MainWindowController.actionToggleFreeSpace), keyEquivalent: "f")
        viewMenu.addItem(withTitle: L10n.tr("menu.view.unknown_space"), action: #selector(MainWindowController.actionToggleUnknownSpace), keyEquivalent: "u")
        viewMenu.addItem(withTitle: L10n.tr("menu.view.filter_grayout"), action: #selector(MainWindowController.actionToggleGrayOut), keyEquivalent: "g")
        viewMenu.addItem(withTitle: L10n.tr("menu.view.duplicates"), action: #selector(MainWindowController.actionToggleDuplicates), keyEquivalent: "d")
        let cleanupItem = NSMenuItem(title: L10n.tr("menu.view.cleanup"), action: #selector(MainWindowController.actionToggleCleanup), keyEquivalent: "d")
        cleanupItem.keyEquivalentModifierMask = [.command, .shift]
        viewMenu.addItem(cleanupItem)
        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: L10n.tr("menu.view.master_scan"), action: #selector(MainWindowController.actionToggleMasterScan), keyEquivalent: "r")
        viewMenu.addItem(withTitle: L10n.tr("menu.view.sub_scan"), action: #selector(MainWindowController.actionToggleSubScan), keyEquivalent: "")
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)

        // Window Menu
        let winItem = NSMenuItem()
        let winMenu = NSMenu(title: L10n.tr("menu.window"))
        winMenu.addItem(withTitle: L10n.tr("menu.window.log_console"), action: #selector(AppDelegate.showLogConsole), keyEquivalent: "k")
        winMenu.addItem(.separator())
        winMenu.addItem(withTitle: L10n.tr("menu.window.tile_horizontally"), action: #selector(AppDelegate.tileWindowsHorizontally), keyEquivalent: "")
        winMenu.addItem(withTitle: L10n.tr("menu.window.tile_vertically"), action: #selector(AppDelegate.tileWindowsVertically), keyEquivalent: "")
        winMenu.addItem(.separator())
        winMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        winMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        winItem.submenu = winMenu
        mainMenu.addItem(winItem)
        NSApp.windowsMenu = winMenu

        // Help Menu
        let helpItem = NSMenuItem()
        let helpMenu = NSMenu(title: L10n.tr("menu.help"))
        helpMenu.addItem(withTitle: L10n.tr("menu.help.filtering"), action: #selector(AppDelegate.showFilteringHelp), keyEquivalent: "")
        helpMenu.addItem(withTitle: L10n.tr("menu.help.tagging"), action: #selector(AppDelegate.showTaggingHelp), keyEquivalent: "")
        helpMenu.addItem(withTitle: L10n.tr("menu.help.cli"), action: #selector(AppDelegate.showCLIHelp), keyEquivalent: "")
        helpMenu.addItem(.separator())
        helpMenu.addItem(withTitle: L10n.tr("menu.help.about"), action: #selector(AppDelegate.showAbout), keyEquivalent: "")
        helpItem.submenu = helpMenu
        mainMenu.addItem(helpItem)
        NSApp.helpMenu = helpMenu

        for item in [appItem, fileItem, editItem, viewItem, winItem, helpItem] {
            if let sub = item.submenu {
                for m in sub.items {
                    if m.action == #selector(AppDelegate.showAbout)
                        || m.action == #selector(AppDelegate.showConfiguration)
                        || m.action == #selector(AppDelegate.showStartDialog)
                        || m.action == #selector(AppDelegate.openSnapshotPanel)
                        || m.action == #selector(AppDelegate.showLogConsole)
                        || m.action == #selector(AppDelegate.tileWindowsHorizontally)
                        || m.action == #selector(AppDelegate.tileWindowsVertically)
                        || m.action == #selector(AppDelegate.showFilteringHelp)
                        || m.action == #selector(AppDelegate.showTaggingHelp)
                        || m.action == #selector(AppDelegate.showCLIHelp) {
                        m.target = delegate
                    }
                }
            }
        }

        return mainMenu
    }
}
