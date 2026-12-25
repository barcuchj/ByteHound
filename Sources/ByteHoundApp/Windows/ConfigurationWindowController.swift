import AppKit
import SwiftUI
import ByteHoundCore

/// Full 5-tab SpaceSniffer Configuration dialog:
/// Geometry, Animation, Behavior (+ Language), Look, Styles (Flat Colors & File Classes).
final class ConfigurationWindowController: NSWindowController {
    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 470),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = L10n.tr("config.title")
        window.center()

        super.init(window: window)
        window.contentView = NSHostingView(rootView: ConfigurationView(onClose: { [weak self] in
            self?.close()
        }))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private struct ConfigurationView: View {
    let onClose: () -> Void
    @State private var cfg: AppConfig = ConfigStore.shared.config
    @State private var selectedClassId: UUID? = ConfigStore.shared.config.fileClasses.first?.id
    @State private var newExtText: String = ""

    var body: some View {
        VStack(spacing: 0) {
            TabView {
                geometryTab.tabItem { Text(L10n.tr("config.tab.geometry")) }
                animationTab.tabItem { Text(L10n.tr("config.tab.animation")) }
                behaviorTab.tabItem { Text(L10n.tr("config.tab.behavior")) }
                lookTab.tabItem { Text(L10n.tr("config.tab.look")) }
                stylesTab.tabItem { Text(L10n.tr("config.tab.styles")) }
            }
            .padding(14)

            Divider()

            HStack {
                Button(L10n.tr("config.reset_all")) {
                    ConfigStore.shared.resetToDefaults()
                    cfg = ConfigStore.shared.config
                }
                Spacer()
                Button(L10n.tr("config.close")) {
                    onClose()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
            .padding(12)
        }
        .frame(width: 620, height: 470)
        .onChange(of: cfg) { newValue in
            ConfigStore.shared.config = newValue
            (NSApp.delegate as? AppDelegate)?.rebuildMainMenu()
        }
    }

    // MARK: - 1. Geometry

    private var geometryTab: some View {
        Form {
            HStack {
                Text(L10n.tr("config.geometry.font_size"))
                Slider(value: $cfg.fontSize, in: 8...18, step: 1)
                Text("\(Int(cfg.fontSize)) pt").frame(width: 44, alignment: .trailing)
            }
            HStack {
                Text(L10n.tr("config.geometry.min_size"))
                Slider(value: $cfg.minElementSizePx, in: 4...40, step: 1)
                Text("\(Int(cfg.minElementSizePx)) px").frame(width: 44, alignment: .trailing)
            }
            HStack {
                Text(L10n.tr("config.geometry.proportions"))
                Slider(value: $cfg.elementProportions, in: 0.5...2.2, step: 0.05)
                Text(String(format: "%.2f", cfg.elementProportions)).frame(width: 44, alignment: .trailing)
            }
            Stepper(
                "\(L10n.tr("config.geometry.initial_detail")) \(cfg.initialDetailLevel)",
                value: $cfg.initialDetailLevel,
                in: 0...8
            )
            Divider()
            Toggle(L10n.tr("config.geometry.show_free"), isOn: $cfg.showFreeSpace)
            Toggle(L10n.tr("config.geometry.show_unknown"), isOn: $cfg.showUnknownSpace)
            Toggle(L10n.tr("config.geometry.sort_items"), isOn: $cfg.sortItemsBySize)
            Toggle(L10n.tr("config.geometry.use_disk_size"), isOn: $cfg.useDiskSize)
        }
        .compatibleGroupedForm()
    }

    // MARK: - 2. Animation

    private var animationTab: some View {
        Form {
            HStack {
                Text(L10n.tr("config.animation.zoom_duration"))
                Slider(value: $cfg.zoomAnimationDurationMs, in: 0...600, step: 20)
                Text("\(Int(cfg.zoomAnimationDurationMs)) ms").frame(width: 54, alignment: .trailing)
            }
            Toggle(L10n.tr("config.animation.dynazoom"), isOn: $cfg.dynaZoom)
            HStack {
                Text(L10n.tr("config.animation.smoothness"))
                Slider(value: $cfg.animationFPS, in: 2...30, step: 1)
                Text("\(Int(cfg.animationFPS)) fps").frame(width: 54, alignment: .trailing)
            }
            Toggle(L10n.tr("config.animation.dynasmooth"), isOn: $cfg.dynaSmooth)
            Toggle(L10n.tr("config.animation.flashing"), isOn: $cfg.enableFlashing)
        }
        .compatibleGroupedForm()
    }

    // MARK: - 3. Behavior & Language

    private var behaviorTab: some View {
        Form {
            Picker(L10n.tr("config.behavior.language"), selection: $cfg.language) {
                ForEach(AppLanguage.allCases, id: \.self) { lang in
                    Text(lang.displayName).tag(lang)
                }
            }
            Text(L10n.tr("config.behavior.language_hint"))
                .font(.caption)
                .foregroundColor(.secondary)
            Divider()
            Toggle(L10n.tr("config.behavior.fsevents"), isOn: $cfg.enableFSEvents)
            Toggle(L10n.tr("config.behavior.xattr"), isOn: $cfg.scanExtendedAttributes)
            Toggle(L10n.tr("config.behavior.flash_hidden"), isOn: $cfg.bounceDockOnComplete)
            Divider()
            Toggle(L10n.tr("config.behavior.tooltip_keep"), isOn: $cfg.keepTooltipOpenOnChange)
            Toggle(L10n.tr("config.behavior.tooltip_dates"), isOn: $cfg.showFileDateAndTime)
            Toggle(L10n.tr("config.behavior.tooltip_age"), isOn: $cfg.showFileAge)
            Divider()
            Toggle(L10n.tr("config.behavior.popup_log"), isOn: $cfg.popupLogConsoleOnEvent)
            Toggle(L10n.tr("config.behavior.log_warnings"), isOn: $cfg.logScanWarnings)
        }
        .compatibleGroupedForm()
    }

    // MARK: - 4. Look

    private var lookTab: some View {
        Form {
            HStack {
                Text(L10n.tr("config.look.level_contrast"))
                Slider(value: $cfg.levelContrast, in: 0.0...0.55, step: 0.02)
                Text(String(format: "%.0f%%", cfg.levelContrast * 100)).frame(width: 44, alignment: .trailing)
            }
            HStack {
                Text(L10n.tr("config.look.border_contrast"))
                Slider(value: $cfg.borderContrast, in: 0.0...1.0, step: 0.05)
                Text(String(format: "%.0f%%", cfg.borderContrast * 100)).frame(width: 44, alignment: .trailing)
            }
            Stepper(
                "\(L10n.tr("config.look.halo_levels")) \(cfg.highlightHaloLevels)",
                value: $cfg.highlightHaloLevels,
                in: 0...5
            )
            Divider()
            Toggle(L10n.tr("config.look.mouse_hover"), isOn: $cfg.mouseHoverHighlight)
            Toggle(L10n.tr("config.look.drop_shadow"), isOn: $cfg.dropShadowOnSelected)
            Toggle(L10n.tr("config.look.mouse_trail"), isOn: $cfg.mouseTrail)
            Toggle(L10n.tr("config.look.filter_grayout"), isOn: $cfg.defaultFilterGrayOut)
        }
        .compatibleGroupedForm()
    }

    // MARK: - 5. Styles (Flat Colors + File Classes)

    private var stylesTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker(L10n.tr("config.styles.default_style"), selection: $cfg.defaultStyle) {
                Text(L10n.tr("config.styles.flat")).tag(VisualizationStyle.flatColors)
                Text(L10n.tr("config.styles.classes")).tag(VisualizationStyle.fileClasses)
            }
            .pickerStyle(.segmented)

            // Flat Colors Row
            HStack(spacing: 14) {
                hexColorPicker(L10n.tr("config.styles.color.drive"), hex: $cfg.driveColorHex)
                hexColorPicker(L10n.tr("config.styles.color.folder"), hex: $cfg.folderColorHex)
                hexColorPicker(L10n.tr("config.styles.color.file"), hex: $cfg.fileColorHex)
                hexColorPicker(L10n.tr("config.styles.color.free"), hex: $cfg.freeSpaceColorHex)
                hexColorPicker(L10n.tr("config.styles.color.unknown"), hex: $cfg.unknownSpaceColorHex)
            }
            .padding(.vertical, 4)

            Divider()

            // File Classes Editor
            HStack(spacing: 12) {
                List(selection: $selectedClassId) {
                    ForEach(cfg.fileClasses) { fc in
                        HStack {
                            Circle()
                                .fill(Color(nsColor: ColorUtils.color(hex: fc.hexColor)))
                                .frame(width: 11, height: 11)
                            Text(fc.name)
                        }
                        .tag(fc.id)
                    }
                }
                .frame(width: 175)

                VStack(alignment: .leading, spacing: 8) {
                    if let idx = cfg.fileClasses.firstIndex(where: { $0.id == selectedClassId }) {
                        TextField("Name", text: $cfg.fileClasses[idx].name)
                            .textFieldStyle(.roundedBorder)
                        hexColorPicker("Color", hex: $cfg.fileClasses[idx].hexColor)
                        Text("Extensions (separated by ';'):")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        TextEditor(text: Binding(
                            get: { cfg.fileClasses[idx].extensionsString },
                            set: { newVal in
                                cfg.fileClasses[idx].extensions = newVal
                                    .split(separator: ";")
                                    .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: ". \n")).lowercased() }
                                    .filter { !$0.isEmpty }
                            }
                        ))
                        .font(.system(.caption, design: .monospaced))
                        .border(Color.gray.opacity(0.3))
                    }
                    HStack {
                        Button(L10n.tr("config.styles.classes.add")) {
                            let newClass = FileClassConfig(name: "Custom", extensions: ["dat"], hexColor: "#3498DB")
                            cfg.fileClasses.append(newClass)
                            selectedClassId = newClass.id
                        }
                        Button(L10n.tr("config.styles.classes.remove")) {
                            if let id = selectedClassId {
                                cfg.fileClasses.removeAll { $0.id == id }
                                selectedClassId = cfg.fileClasses.first?.id
                            }
                        }
                        .disabled(selectedClassId == nil)
                        Spacer()
                        Button(L10n.tr("config.styles.classes.reset")) {
                            cfg.fileClasses = AppConfig.defaultFileClasses
                            selectedClassId = cfg.fileClasses.first?.id
                        }
                    }
                }
            }
        }
    }

    private func hexColorPicker(_ label: String, hex: Binding<String>) -> some View {
        let colorBinding = Binding<Color>(
            get: { Color(nsColor: ColorUtils.color(hex: hex.wrappedValue)) },
            set: { newColor in
                hex.wrappedValue = ColorUtils.hexString(from: NSColor(newColor))
            }
        )
        return VStack(spacing: 3) {
            ColorPicker("", selection: colorBinding, supportsOpacity: false)
                .labelsHidden()
            Text(label)
                .font(.caption2)
                .lineLimit(1)
        }
    }
}
