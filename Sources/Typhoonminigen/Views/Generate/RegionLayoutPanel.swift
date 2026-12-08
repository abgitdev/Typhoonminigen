import SwiftUI
import Foundation

// The form owns the draft independently of this panel's visibility and geometry.
@MainActor
struct RegionLayoutPanel: View {
    @Binding var globalPrompt: String
    @Binding var backgroundPrompt: String
    let profileDescription: String
    let canvasWidth: Int
    let canvasHeight: Int
    @Binding var isEnabled: Bool
    @Binding var regions: [RegionDescriptor]
    @Binding var selectedRegionID: UUID?
    @Binding var isPresented: Bool
    @Binding var isCollapsed: Bool
    @Binding var panelSize: CGSize
    @Binding var panelOffset: CGSize
    let containerSize: CGSize
    let scopeIssue: L10n.Message?
    var allowsEnableToggle = true
    var showsSavedBehavior = false
    var upgradeAccessibilityPrefix = "generate.region"
    var onUpgrade: () -> Void = {}
    var onCanvasSizeChange: ((Int, Int) -> Void)? = nil
    var selectedTier: ModelTier? = nil
    var onTierChange: ((ModelTier) -> Void)? = nil
    var openModels: (() -> Void)? = nil
    var modelSetup: ModelSetupController? = nil
    var missingModelPart: ImportableComponent? = nil
    var onDraftChange: () -> Void = {}
    var onFrameChange: (CGRect) -> Void = { _ in }
    var onCoordinateCommitStatusChange: (String, Bool) -> Void = { _, _ in }
    @State private var moveOrigin: CGSize?
    @State private var resizeOrigin: CGSize?
    @State private var canvasTool: RegionCanvasTool = .move

    private var fittedSize: CGSize {
        let available = CGSize(width: max(1, containerSize.width - 16),
                               height: max(1, containerSize.height - 16))
        return CGSize(width: min(available.width, max(min(480, available.width), panelSize.width)),
                      height: isCollapsed ? min(44, available.height)
                        : min(available.height, max(min(280, available.height), panelSize.height)))
    }
    private var fittedOffset: CGSize {
        CGSize(width: min(max(8, panelOffset.width), max(8, containerSize.width - fittedSize.width - 8)),
               height: min(max(8, panelOffset.height), max(8, containerSize.height - fittedSize.height - 8)))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if !isCollapsed {
                Divider()
                if allowsEnableToggle {
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle(L10n.tr("Use regions"), isOn: enabledBinding)
                            .toggleStyle(.switch).font(.fx(12))
                            .accessibilityIdentifier("generate.region.enabled")
                        Text(L10n.tr("Region stays enabled until you turn it off. Closing this panel keeps the regions active."))
                            .font(.fx(10)).foregroundStyle(Color.fxText2).fixedSize(horizontal: false, vertical: true)
                    }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    Divider()
                }
                if let selectedTier, let onTierChange {
                    HStack {
                        Text(L10n.tr("Model")).font(.fx(12, weight: .semibold))
                        Menu {
                            ForEach([ModelTier.klein4B, .klein9B], id: \.self) { tier in
                                Button { onTierChange(tier) } label: {
                                    if tier == selectedTier { Label(tier.shortName, systemImage: "checkmark") }
                                    else { Text(tier.shortName) }
                                }.accessibilityIdentifier("generate.region.model." + tier.rawValue)
                            }
                        } label: { Text(selectedTier.shortName).font(.fx(12)) }
                        .accessibilityIdentifier("generate.region.model")
                        Spacer()
                    }.padding(10)
                    Divider()
                }
                if let onCanvasSizeChange {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Text(L10n.tr("Canvas size")).font(.fx(12, weight: .semibold))
                            Menu {
                                ForEach(RegionCanvasPreset.all) { preset in
                                    Button { onCanvasSizeChange(preset.width, preset.height) } label: {
                                        if preset.width == canvasWidth && preset.height == canvasHeight {
                                            Label(preset.label, systemImage: "checkmark")
                                        } else { Text(preset.label) }
                                    }
                                    .accessibilityIdentifier(upgradeAccessibilityPrefix + ".canvas." + preset.id)
                                }
                            } label: {
                                Text(RegionCanvasPreset.all.first(where: { $0.width == canvasWidth && $0.height == canvasHeight })?.label
                                     ?? "\(canvasWidth) × \(canvasHeight)")
                                    .font(.fxMono(11))
                            }
                            .accessibilityIdentifier(upgradeAccessibilityPrefix + ".canvas.size")
                            Button { onCanvasSizeChange(canvasHeight, canvasWidth) } label: {
                                Image(systemName: "arrow.left.arrow.right")
                            }
                            .help(L10n.tr("Swap width and height (portrait ↔ landscape)"))
                            .accessibilityLabel(L10n.tr("Swap width and height (portrait ↔ landscape)"))
                            .accessibilityIdentifier(upgradeAccessibilityPrefix + ".canvas.swap")
                        }
                        Text(L10n.tr("Changing the canvas keeps your regions in the same relative positions."))
                            .font(.fx(10)).foregroundStyle(Color.fxText2).fixedSize(horizontal: false, vertical: true)
                    }
                    .disabled(allowsEnableToggle && !isEnabled)
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    Divider()
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(profileDescription)
                            .font(.fx(10)).foregroundStyle(Color.fxText2).fixedSize(horizontal: false, vertical: true)
                        if showsSavedBehavior {
                            HStack(spacing: 8) {
                                Text(L10n.tr("Saved Region behavior")).font(.fx(11))
                                    .foregroundStyle(Color.fxText2)
                                    .accessibilityIdentifier(upgradeAccessibilityPrefix + ".savedBehavior")
                                Spacer()
                                Button(L10n.tr("Use updated Region"), action: onUpgrade)
                                    .font(.fx(11))
                                    .accessibilityIdentifier(upgradeAccessibilityPrefix + ".upgrade")
                            }
                            Text(L10n.tr("Your prompts and areas stay the same. The update changes how the scene is generated."))
                                .font(.fx(10)).foregroundStyle(Color.fxText3)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if isEnabled, let scopeIssue {
                            Text(L10n.tr(scopeIssue)).font(.fx(11)).foregroundStyle(Color.fxWarning)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("generate.region.scope")
                            if let modelSetup {
                                HStack {
                                    FindModelFolderButton(setup: modelSetup, location: .region)
                                        .buttonStyle(.borderedProminent)
                                    if let missingModelPart, modelSetup.canDownloadPart(missingModelPart) {
                                        ModelPartDownloadButton(setup: modelSetup, part: missingModelPart)
                                    }
                                }
                            } else if let openModels { Button(L10n.tr("Open Models"), action: openModels) }
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L10n.tr("Background")).font(.fx(12, weight: .semibold))
                            TextEditor(text: Binding(get: { backgroundPrompt }, set: {
                                backgroundPrompt = $0; onDraftChange()
                            }))
                                .font(.fx(12)).scrollContentBackground(.hidden)
                                .padding(4).frame(height: 80).fxInsetField()
                                .accessibilityLabel(L10n.tr("Background prompt"))
                                .accessibilityIdentifier("generate.region.background")
                            Text(L10n.tr("Describe the environment; draw an area for each object."))
                                .font(.fx(10)).foregroundStyle(Color.fxText3)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .disabled(allowsEnableToggle && !isEnabled)
                        if wideLayout {
                            HStack(alignment: .top, spacing: 12) {
                                canvasEditor.frame(maxWidth: .infinity)
                                ScrollView { regionRows }
                                    .frame(width: rowColumnWidth, height: max(320, fittedSize.height - 240))
                            }
                            .disabled(allowsEnableToggle && !isEnabled)
                        } else {
                            canvasEditor.disabled(allowsEnableToggle && !isEnabled)
                            regionRows.disabled(allowsEnableToggle && !isEnabled)
                        }
                    }
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                Divider()
                HStack(spacing: 6) {
                    Menu {
                        Button(L10n.tr("Move left")) { panelOffset.width = fittedOffset.width - 16 }
                        Button(L10n.tr("Move right")) { panelOffset.width = fittedOffset.width + 16 }
                        Button(L10n.tr("Move up")) { panelOffset.height = fittedOffset.height - 16 }
                        Button(L10n.tr("Move down")) { panelOffset.height = fittedOffset.height + 16 }
                        Button(L10n.tr("Make smaller")) { resizeWindow(by: -24) }
                        Button(L10n.tr("Make larger")) { resizeWindow(by: 24) }
                        Button(L10n.tr("Reset region window")) {
                            panelOffset = CGSize(width: 16, height: 16)
                            panelSize = CGSize(width: 900, height: 740)
                        }
                    } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                    .menuStyle(.borderlessButton).fixedSize()
                    .accessibilityLabel(L10n.tr("Move and resize region window"))
                    Spacer()
                    Image(systemName: "arrow.down.right")
                        .padding(6).contentShape(Rectangle())
                        .gesture(DragGesture(coordinateSpace: .global).onChanged { value in
                            if resizeOrigin == nil { resizeOrigin = fittedSize }
                            guard let origin = resizeOrigin else { return }
                            panelSize = CGSize(width: origin.width + value.translation.width,
                                               height: origin.height + value.translation.height)
                        }.onEnded { _ in resizeOrigin = nil })
                        .accessibilityHidden(true) // Menu supplies native keyboard/AX alternatives.
                }.font(.fx(11)).foregroundStyle(Color.fxText2).padding(.horizontal, 10)
            }
        }
        .frame(width: fittedSize.width, height: fittedSize.height)
        .fxCard(padding: 0, radius: 12, glassControl: true)
        .foregroundStyle(Color.fxText)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.tr("Regions"))
        .preferredColorScheme(AppAppearance.shared.theme.colorScheme)
        .background(GeometryReader { geometry in
            Color.clear
                .onAppear { onFrameChange(geometry.frame(in: .global)) }
                .onChange(of: geometry.frame(in: .global)) { _, frame in onFrameChange(frame) }
        })
        .offset(x: fittedOffset.width, y: fittedOffset.height)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text(allowsEnableToggle ? (isEnabled ? L10n.tr("Region · On") : L10n.tr("Region · Off")) : L10n.tr("Regions")).font(.fx(13, weight: .semibold))
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                .gesture(DragGesture(coordinateSpace: .global).onChanged { value in
                    if moveOrigin == nil { moveOrigin = fittedOffset }
                    guard let origin = moveOrigin else { return }
                    panelOffset = CGSize(width: origin.width + value.translation.width,
                                         height: origin.height + value.translation.height)
                }.onEnded { _ in moveOrigin = nil })
            Button { isCollapsed.toggle() } label: { Image(systemName: isCollapsed ? "chevron.down" : "chevron.up") }
                .accessibilityLabel(isCollapsed ? L10n.tr("Expand region window") : L10n.tr("Minimize region window"))
            Button { isPresented = false } label: { Image(systemName: "xmark") }
                .accessibilityLabel(L10n.tr("Close region window"))
                .accessibilityIdentifier("generate.region.close")
                .keyboardShortcut(.cancelAction)
            // Parent disables Stop's Escape shortcut while this panel is shown.
            // Native Return/Tab editing remains unchanged.
        }.buttonStyle(.plain).padding(.horizontal, 14).frame(height: 44)
    }
    private var enabledBinding: Binding<Bool> {
        Binding(get: { isEnabled }, set: { value in
            if value { createDraftsIfEmpty() }
            isEnabled = value; onDraftChange()
        })
    }
    private var wideLayout: Bool { fittedSize.width >= 780 }
    private var rowColumnWidth: CGFloat { min(340, max(260, fittedSize.width * 0.34)) }
    private var canvasDisplayHeight: CGFloat {
        let width = fittedSize.width - 20 - (wideLayout ? rowColumnWidth + 12 : 0)
        return min(width * CGFloat(canvasHeight) / CGFloat(max(1, canvasWidth)), max(240, fittedSize.height - 260))
    }
    private var canvasEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker(L10n.tr("Canvas tool"), selection: $canvasTool) {
                Text(L10n.tr("Draw")).tag(RegionCanvasTool.draw)
                Text(L10n.tr("Move")).tag(RegionCanvasTool.move)
            }.pickerStyle(.segmented)
                .accessibilityIdentifier("generate.region.canvasTool")
            RegionCanvas(regions: $regions, selectedRegionID: $selectedRegionID,
                         tool: $canvasTool, aspect: CGFloat(canvasWidth) / CGFloat(max(1, canvasHeight)), onDraftChange: onDraftChange)
                .frame(height: canvasDisplayHeight)
            HStack {
                Button(regions.isEmpty ? L10n.tr("Add object region") : L10n.tr("Add region"), action: addRegion)
                    .disabled(regions.count >= 4)
                    .accessibilityIdentifier("generate.region.add")
                Button(L10n.tr("Remove selected"), action: removeSelected)
                    .disabled(selectedIndex == nil)
                    .accessibilityIdentifier("generate.region.remove")
            }
            Text(L10n.tr("Draw replaces the selected area. Move selects and moves an area."))
                .font(.fx(10)).foregroundStyle(Color.fxText3)
                .fixedSize(horizontal: false, vertical: true)
            Text(L10n.tr("Areas guide object placement. The model decides overlap and depth from your descriptions."))
                .font(.fx(10)).foregroundStyle(Color.fxText3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
    private var regionRows: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(regions.enumerated()), id: \.element.id) { index, region in
                RegionRow(index: index, descriptor: descriptorBinding(region.id),
                          selected: selectedRegionID == region.id,
                          select: { selectedRegionID = region.id },
                          remove: { removeRegion(region.id) },
                          onDraftChange: onDraftChange,
                          onCoordinateCommitStatusChange: onCoordinateCommitStatusChange)
            }
            if !regions.isEmpty {
                HStack {
                    Button(L10n.tr("Move earlier")) { moveSelected(by: -1) }
                        .disabled(selectedIndex.map { $0 == 0 } ?? true)
                        .accessibilityIdentifier("generate.region.moveEarlier")
                    Button(L10n.tr("Move later")) { moveSelected(by: 1) }
                        .disabled(selectedIndex.map { $0 == regions.count - 1 } ?? true)
                        .accessibilityIdentifier("generate.region.moveLater")
                }
            }
        }.padding(1)
    }
    private func createDraftsIfEmpty() {
        guard regions.isEmpty else { return } // Never discard an imported nonempty malformed source.
        regions = [RegionDescriptor(prompt: "", box: [0.25, 0.25, 0.75, 0.75])]
        selectedRegionID = regions[0].id; onDraftChange()
    }
    private var selectedIndex: Int? { regions.firstIndex { $0.id == selectedRegionID } }
    private func addRegion() {
        guard regions.count < 4 else { return }
        let descriptor = RegionDescriptor(prompt: "", box: [0.25, 0.25, 0.75, 0.75])
        regions.append(descriptor); selectedRegionID = descriptor.id; canvasTool = .move
        onDraftChange()
    }
    private func removeSelected() {
        guard let id = selectedRegionID else { return }
        removeRegion(id)
    }
    private func removeRegion(_ id: UUID) {
        guard let index = regions.firstIndex(where: { $0.id == id }) else { return }
        for coordinate in 0..<4 { onCoordinateCommitStatusChange("\(id.uuidString).\(coordinate)", true) }
        regions.remove(at: index)
        if selectedRegionID == id {
            selectedRegionID = regions.isEmpty ? nil : regions[min(index, regions.count - 1)].id
        }
        onDraftChange()
    }
    private func moveSelected(by distance: Int) {
        guard let index = selectedIndex, regions.indices.contains(index + distance) else { return }
        regions.swapAt(index, index + distance); onDraftChange()
    }
    private func resizeWindow(by delta: CGFloat) {
        panelSize = CGSize(width: fittedSize.width + delta, height: fittedSize.height + delta)
    }
    private func descriptorBinding(_ id: UUID) -> Binding<RegionDescriptor> {
        Binding(get: { regions.first { $0.id == id } ?? RegionDescriptor(id: id, prompt: "", box: []) },
                set: { value in
                    guard let index = regions.firstIndex(where: { $0.id == id }) else { return }
                    regions[index] = value
                })
    }
}

@MainActor
private struct RegionRow: View {
    let index: Int
    @Binding var descriptor: RegionDescriptor
    let selected: Bool
    let select: () -> Void
    let remove: () -> Void
    let onDraftChange: () -> Void
    let onCoordinateCommitStatusChange: (String, Bool) -> Void
    private var axes: [L10n.Message] {
        // Explicit markers keep these dynamically selected labels in catalog extraction.
        [L10n.message("Left (%)"), L10n.message("Top (%)"),
         L10n.message("Right (%)"), L10n.message("Bottom (%)")]
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(action: select) {
                    HStack {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        Text(L10n.tr("Region \(index + 1)")); Spacer()
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).font(.fx(12, weight: .semibold))
                    .accessibilityIdentifier("generate.region.\(index + 1).select")
                Button(action: remove) { Image(systemName: "trash") }
                    .buttonStyle(.plain).padding(4)
                    .accessibilityLabel(L10n.tr("Remove"))
                    .accessibilityIdentifier("generate.region.\(index + 1).remove")
            }
            Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                ForEach(0..<2, id: \.self) { row in
                    GridRow {
                        ForEach(0..<2, id: \.self) { column in
                            let coordinate = row * 2 + column
                            RegionPercentField(label: axes[coordinate],
                                               value: coordinateBinding(coordinate),
                                               identifier: "generate.region.\(index + 1).coordinate.\(coordinate)",
                                               onCommit: onDraftChange,
                                               onValidityChange: { valid in
                                                   onCoordinateCommitStatusChange("\(descriptor.id.uuidString).\(coordinate)", valid)
                                               })
                        }
                    }
                }
            }
            TextEditor(text: Binding(get: { descriptor.prompt }, set: { text in
                descriptor.prompt = text; onDraftChange()
            }))
                .font(.fx(12)).scrollContentBackground(.hidden)
                .padding(4).frame(height: 80).fxInsetField()
                .accessibilityLabel(L10n.tr("Region \(index + 1) prompt"))
                .accessibilityIdentifier("generate.region.\(index + 1).prompt")
            // Native TextEditor keeps literal multiline Unicode and normal Return/Tab/VoiceOver behavior.
        }.padding(10)
            .background(Color.fxInsetSoft, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(selected ? Color.fxAccent : Color.fxBorder))
    }
    private func coordinateBinding(_ coordinate: Int) -> Binding<Double> {
        Binding(get: { descriptor.box.count == 4 ? descriptor.box[coordinate] * 100 : 0 },
                set: { percent in
                    guard descriptor.box.count == 4, percent.isFinite else { return }
                    descriptor.box = RegionCanvasGeometry.edit(descriptor.box, coordinate: coordinate,
                                                               value: percent / 100)
                })
    }
}

@MainActor
private struct RegionPercentField: View {
    let label: L10n.Message
    @Binding var value: Double
    let identifier: String
    let onCommit: () -> Void
    let onValidityChange: (Bool) -> Void
    @State private var text = ""
    @State private var committedDisplayText = ""
    @State private var invalid = false
    @FocusState private var focused: Bool
    private var formatter: NumberFormatter {
        let f = NumberFormatter(); f.locale = L10n.locale; f.numberStyle = .decimal
        f.usesGroupingSeparator = false; f.minimumFractionDigits = 0; f.maximumFractionDigits = 4
        f.isLenient = false; return f
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(L10n.tr(label)).font(.fx(10)).foregroundStyle(Color.fxText2)
            TextField("", text: $text).textFieldStyle(.plain).font(.fx(12))
                .padding(6).fxInsetField().focused($focused)
                .accessibilityLabel(L10n.tr(label)).accessibilityIdentifier(identifier)
                .onSubmit(commit).onAppear { syncText(); onValidityChange(true) }
                .onDisappear { onValidityChange(true) } // Discard native uncommitted entry; stored bounds remain unchanged.
                .onChange(of: text) { _, _ in
                    if focused { onValidityChange(text == committedDisplayText) }
                }
                .onChange(of: focused) { _, active in if !active { commit() } }
                .onChange(of: value) { _, _ in if !focused { syncText() } }
            if invalid {
                Text(L10n.tr("Enter a number from 0 to 100."))
                    .font(.fx(10)).foregroundStyle(Color.fxDanger)
            }
        }
    }
    private func syncText() {
        committedDisplayText = formatter.string(from: NSNumber(value: value)) ?? ""
        text = committedDisplayText
        invalid = false
    }
    private func parsedNumber() -> Double? {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var unsigned = input
        if unsigned.first == "+" || unsigned.first == "-" { unsigned.removeFirst() }
        let parts = unsigned.components(separatedBy: formatter.decimalSeparator ?? ".")
        guard !input.isEmpty, parts.count <= 2,
              parts.contains(where: { !$0.isEmpty }),
              parts.allSatisfy({ $0.unicodeScalars.allSatisfy(CharacterSet.decimalDigits.contains) }),
              let number = formatter.number(from: input), number.doubleValue.isFinite else {
            return nil
        }
        return number.doubleValue
    }
    private func commit() {
        // Display precision is not recipe precision. Merely focusing/reading a rounded
        // field must not alter original geometry or trigger the pointer minimum extent.
        guard text != committedDisplayText else { invalid = false; onValidityChange(true); return }
        guard let number = parsedNumber(), (0...100).contains(number) else { invalid = true; onValidityChange(false); return }
        guard number != value else { syncText(); onValidityChange(true); return }
        value = number; onCommit(); syncText(); onValidityChange(true)
    }
}

// Pointer geometry uses the output aspect ratio, independent of resultImageFrame/zoom/pan.
// UI extent applies only to an explicit edit; opening/restoring never rewrites saved coordinates.
private enum RegionCanvasGeometry {
    static let minimumX = 2.0 / 1000
    static let minimumY = 2.0 / 1000
    static func canvas(in size: CGSize, aspect: CGFloat) -> CGRect {
        let width = max(1, min(max(1, size.width - 12), max(1, size.height - 12) * aspect))
        let height = width / aspect
        return CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2,
                      width: width, height: height)
    }
    static func point(_ point: CGPoint, in frame: CGRect) -> CGPoint {
        CGPoint(x: min(1, max(0, (point.x - frame.minX) / frame.width)),
                y: min(1, max(0, (point.y - frame.minY) / frame.height)))
    }
    static func rect(_ box: [Double], in frame: CGRect) -> CGRect? {
        guard box.count == 4, box.allSatisfy(\.isFinite), box[0] < box[2], box[1] < box[3] else { return nil }
        return CGRect(x: frame.minX + box[0] * frame.width, y: frame.minY + box[1] * frame.height,
                      width: (box[2] - box[0]) * frame.width, height: (box[3] - box[1]) * frame.height)
    }
    static func edit(_ box: [Double], coordinate: Int, value: Double) -> [Double] {
        guard box.count == 4, (0..<4).contains(coordinate), value.isFinite else { return box }
        var b = box; let value = min(1, max(0, value))
        let minimum = coordinate % 2 == 0 ? minimumX : minimumY
        switch coordinate {
        case 0: b[0] = min(value, max(0, b[2] - minimum))
        case 1: b[1] = min(value, max(0, b[3] - minimum))
        case 2: b[2] = max(value, min(1, b[0] + minimum))
        default: b[3] = max(value, min(1, b[1] + minimum))
        }
        return b
    }
    static func move(_ box: [Double], by translation: CGSize, in frame: CGRect) -> [Double] {
        guard box.count == 4 else { return box }
        let dx = min(1 - box[2], max(-box[0], translation.width / frame.width))
        let dy = min(1 - box[3], max(-box[1], translation.height / frame.height))
        return [box[0] + dx, box[1] + dy, box[2] + dx, box[3] + dy]
    }
    static func drawn(from start: CGPoint, to end: CGPoint) -> [Double] {
        let x0 = min(Double(start.x), Double(end.x)), y0 = min(Double(start.y), Double(end.y))
        let width = max(minimumX, abs(Double(end.x - start.x)))
        let height = max(minimumY, abs(Double(end.y - start.y)))
        let left = min(x0, 1 - width), top = min(y0, 1 - height)
        return [left, top, left + width, top + height]
    }
}

private enum RegionCanvasTool: Hashable { case draw, move }

@MainActor
private struct RegionCanvas: View {
    @Binding var regions: [RegionDescriptor]
    @Binding var selectedRegionID: UUID?
    @Binding var tool: RegionCanvasTool
    let aspect: CGFloat
    let onDraftChange: () -> Void
    @State private var seed: RegionDescriptor?
    @State private var drawOrigin: CGPoint?
    var body: some View {
        GeometryReader { viewport in
            let square = RegionCanvasGeometry.canvas(in: viewport.size, aspect: aspect)
            ZStack(alignment: .topLeading) {
                Rectangle().fill(Color.fxCanvas)
                    .overlay(Rectangle().stroke(Color.fxBorder))
                    .frame(width: square.width, height: square.height)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named("RegionCanvas"))
                        .onChanged { drag in
                            guard tool == .draw, let id = selectedRegionID,
                                  let index = regions.firstIndex(where: { $0.id == id }) else { return }
                            if drawOrigin == nil { drawOrigin = RegionCanvasGeometry.point(drag.startLocation, in: square) }
                            guard let origin = drawOrigin else { return }
                            regions[index].box = RegionCanvasGeometry.drawn(from: origin,
                                to: RegionCanvasGeometry.point(drag.location, in: square)); onDraftChange()
                        }.onEnded { _ in
                            if drawOrigin != nil { tool = .move }
                            drawOrigin = nil
                        })
                    .offset(x: square.minX, y: square.minY)
                ForEach(Array(regions.enumerated()), id: \.element.id) { index, region in
                    if let rect = RegionCanvasGeometry.rect(region.box, in: square) {
                        let selected = selectedRegionID == region.id
                        Rectangle().fill(selected ? Color.fxAccentSoft : Color.fxInsetSoft.opacity(0.6))
                            .overlay(Rectangle().stroke(Color.fxAccent, style: StrokeStyle(lineWidth: selected ? 2 : 1,
                                dash: index == 0 ? [] : [5, 3])))
                            .overlay(alignment: .topLeading) {
                                Text("\(index + 1)").font(.fx(11, weight: .bold)).foregroundStyle(Color.fxText)
                                    .padding(4).background(Color.fxInset).allowsHitTesting(false)
                            }
                            .frame(width: rect.width, height: rect.height)
                            .contentShape(Rectangle()).onTapGesture { selectedRegionID = region.id }
                            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named("RegionCanvas")).onChanged { drag in
                                if seed == nil { seed = region; selectedRegionID = region.id }
                                guard let seed, seed.id == region.id else { return }
                                update(region.id, box: RegionCanvasGeometry.move(seed.box, by: drag.translation, in: square))
                            }.onEnded { _ in seed = nil })
                            .allowsHitTesting(tool == .move)
                            .offset(x: rect.minX, y: rect.minY)
                        if selected && tool == .move {
                            Circle().fill(Color.fxAccent).frame(width: 12, height: 12)
                                .contentShape(Rectangle())
                                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("RegionCanvas")).onChanged { drag in
                                    if seed == nil { seed = region }
                                    guard let seed, seed.id == region.id else { return }
                                    var box = RegionCanvasGeometry.edit(seed.box, coordinate: 2,
                                        value: seed.box[2] + drag.translation.width / square.width)
                                    box = RegionCanvasGeometry.edit(box, coordinate: 3,
                                        value: seed.box[3] + drag.translation.height / square.height)
                                    update(region.id, box: box)
                                }.onEnded { _ in seed = nil })
                                .offset(x: rect.maxX - 6, y: rect.maxY - 6)
                        }
                    }
                }
            }.coordinateSpace(name: "RegionCanvas")
                .accessibilityHidden(true) // Native selection buttons + four fields cover all canvas operations.
        }
    }
    private func update(_ id: UUID, box: [Double]) {
        guard let index = regions.firstIndex(where: { $0.id == id }) else { return }
        regions[index].box = box; onDraftChange()
    }
}
