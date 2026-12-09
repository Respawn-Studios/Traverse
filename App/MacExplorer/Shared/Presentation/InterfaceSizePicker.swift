import AppKit
import SwiftUI

/// One stateful sample moves between columns and rows. Text is never reduced
/// merely to keep a side-by-side preview, and slider focus survives reflow.
struct InterfaceSizePicker: View {
    @ObservedObject var settings: BrowserSettings
    var onArrangementChanged: ((Bool) -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var initial: InterfaceSize?
    @State private var draftPercent: Int
    @State private var isDragging = false

    init(settings: BrowserSettings, onArrangementChanged: ((Bool) -> Void)? = nil) {
        self.settings = settings
        self.onArrangementChanged = onArrangementChanged
        _draftPercent = State(initialValue: settings.interfaceSize.percent)
    }

    private var draftScale: CGFloat { CGFloat(draftPercent) / 100 }

    var body: some View {
        AdaptiveToolColumns(minimumWidth: 520, onArrangementChanged: onArrangementChanged) {
            controls
        } trailing: {
            sample
        }
        .onAppear {
            if initial == nil { initial = settings.interfaceSize }
            draftPercent = settings.interfaceSize.percent
        }
        .onChange(of: settings.interfaceSize) { _, next in
            if !isDragging, draftPercent != next.percent {
                withAnimation(reduceMotion ? nil : .interactiveSpring(response: 0.2, dampingFraction: 0.88)) {
                    draftPercent = next.percent
                }
            }
        }
        .accessibilityIdentifier("interface-size-picker")
    }

    private func applyPreset(_ percent: Int) {
        isDragging = false
        withAnimation(reduceMotion ? nil : .interactiveSpring(response: 0.2, dampingFraction: 0.88)) {
            draftPercent = percent
        }
        settings.interfaceSize = InterfaceSize(percent)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Text and controls").interfaceFont(.headline)
                Spacer(minLength: 8)
                Text("\(draftPercent)%").monospacedDigit().interfaceFont(.callout)
            }
            InterfaceSizeSlider(
                value: draftPercent,
                onLiveChange: { percent, dragging in
                    isDragging = dragging
                    withAnimation(reduceMotion ? nil : .interactiveSpring(response: 0.16, dampingFraction: 0.88)) {
                        draftPercent = percent
                    }
                    if !dragging {
                        settings.interfaceSize = InterfaceSize(percent)
                    }
                }
            ).frame(height: 24)
            HStack(spacing: 6) {
                ForEach([100, 110, 125, 150], id: \.self) { value in
                    Button("\(value)%") { applyPreset(value) }
                        .buttonStyle(.bordered)
                        .accessibilityAddTraits(draftPercent == value ? .isSelected : [])
                }
            }
            HStack {
                Button("Reset") { applyPreset(InterfaceSize.standard.percent) }
                    .disabled(draftPercent == InterfaceSize.standard.percent && settings.interfaceSize == .standard)
                if let initial {
                    Button("Revert") { applyPreset(initial.percent) }
                        .disabled(draftPercent == initial.percent && settings.interfaceSize == initial)
                }
            }
            Text("Drag smoothly to preview; release to apply across open windows.")
                .interfaceFont(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var sample: some View {
        let palette = ThemedPreviewPalette(settings: settings)
        return ZStack {
            if palette.usesAnyGlass {
                palette.glassBackdropGradient
            }
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 7) {
                    Image(systemName: "folder").foregroundStyle(palette.secondaryText(for: .navigationBar))
                    Text("Preview · Downloads")
                        .font(.system(size: 12 * draftScale, weight: .medium))
                        .foregroundStyle(palette.primaryText(for: .navigationBar))
                    Spacer(minLength: 0)
                }
                .padding(10)
                .background(palette.surfaceFill(for: .navigationBar))
                Divider()
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text("Name"); Spacer(); Text("Size")
                    }
                    .font(.system(size: 10 * draftScale, weight: .semibold))
                    .foregroundStyle(palette.secondaryText(for: .fileContent))
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    previewRow("Project reference notes.txt", symbol: "doc.text", size: "24 KB", selected: true, palette: palette)
                    previewRow("Design resources", symbol: "folder", size: "-", selected: false, palette: palette)
                }
                .background(palette.surfaceFill(for: .fileContent))
                Divider()
                HStack { Text("2 items"); Spacer(); Image(systemName: "tablecells") }
                    .font(.system(size: 10 * draftScale))
                    .foregroundStyle(palette.secondaryText(for: .statusBar))
                    .padding(10)
                    .background(palette.surfaceFill(for: .statusBar))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.7))
        .accessibilityElement(children: .contain).accessibilityLabel("Interface size preview; generated items")
    }

    private func previewRow(_ name: String, symbol: String, size: String, selected: Bool, palette: ThemedPreviewPalette) -> some View {
        HStack(spacing: 8 * draftScale) {
            Image(systemName: symbol)
                .font(.system(size: 13 * draftScale))
                .foregroundStyle(palette.secondaryText(for: .fileContent))
                .frame(width: 18 * draftScale)
            Text(name)
                .foregroundStyle(palette.primaryText(for: .fileContent))
                .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 6)
            Text(size)
                .foregroundStyle(palette.secondaryText(for: .fileContent))
                .monospacedDigit()
        }
        .font(.system(size: 13 * draftScale)).padding(.horizontal, 10).frame(minHeight: 29 * draftScale)
        .background(selected ? palette.accent(for: .fileContent).opacity(0.20) : .clear)
        .help(name)
    }
}

/// Keep a native keyboard/accessibility control alive while the preview moves.
private struct InterfaceSizeSlider: NSViewRepresentable {
    let value: Int
    let onLiveChange: (Int, Bool) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSSlider {
        let slider = NSSlider(value: Double(value), minValue: 100, maxValue: 150,
            target: context.coordinator, action: #selector(Coordinator.changed(_:)))
        slider.numberOfTickMarks = 11; slider.allowsTickMarkValuesOnly = true
        slider.tickMarkPosition = .below; slider.isContinuous = true
        slider.setAccessibilityLabel("Interface size")
        slider.setAccessibilityIdentifier("interface-size-slider")
        return slider
    }
    func updateNSView(_ slider: NSSlider, context: Context) {
        context.coordinator.parent = self
        if slider.integerValue != value { slider.integerValue = value }
        slider.setAccessibilityValueDescription("\(value) percent")
    }
    @MainActor final class Coordinator: NSObject {
        var parent: InterfaceSizeSlider
        init(_ parent: InterfaceSizeSlider) { self.parent = parent }
        @objc func changed(_ sender: NSSlider) {
            let dragging = NSApp.currentEvent?.type == .leftMouseDragged
            parent.onLiveChange(sender.integerValue, dragging)
        }
    }
}
