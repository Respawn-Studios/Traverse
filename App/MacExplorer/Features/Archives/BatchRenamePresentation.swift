import FileOperations
import SwiftUI

/// One configurable step inside a multi-step power-user Batch Rename pipeline.
struct BatchRenameStep: Identifiable, Equatable, Sendable {
    enum Mode: String, CaseIterable, Sendable {
        case add = "Add Text"
        case replace = "Find & Replace"
        case changeCase = "Change Case"
        case template = "Template & Number"
        case extensionChange = "Extension"
    }

    enum ExtensionAction: String, CaseIterable, Sendable {
        case keep = "Keep"
        case lowercase = "lowercase"
        case uppercase = "UPPERCASE"
        case replace = "Replace"
    }

    var id = UUID()
    var enabled = true
    var mode: Mode = .add
    var prefix = ""
    var suffix = ""
    var find = ""
    var replacement = ""
    var useRegex = false
    var caseSensitive = true
    var caseStyle: BatchRenameRule.CaseStyle = .lowercase
    var templatePattern = "{name}_{counter:001}"
    var start = 1
    var step = 1
    var digits = 3
    var extensionAction: ExtensionAction = .keep
    var newExtension = ""
    var preserveExtension = true

    var rule: BatchRenameRule {
        switch mode {
        case .add:
            .addText(prefix: prefix, suffix: suffix, preserveExtension: preserveExtension)
        case .replace:
            if useRegex {
                .regexReplace(pattern: find, with: replacement, caseSensitive: caseSensitive, preserveExtension: preserveExtension)
            } else {
                .replace(find: find, with: replacement, preserveExtension: preserveExtension)
            }
        case .changeCase:
            .changeCase(style: caseStyle, preserveExtension: preserveExtension)
        case .template:
            .template(pattern: templatePattern, start: start, step: step, digits: digits, preserveExtension: preserveExtension)
        case .extensionChange:
            switch extensionAction {
            case .keep: .extensionChange(.keep)
            case .lowercase: .extensionChange(.lowercase)
            case .uppercase: .extensionChange(.uppercase)
            case .replace: .extensionChange(.replace(newExtension))
            }
        }
    }
}

/// Shared naming controls and preview, independent of local-file or ZIP
/// transaction ownership. Neither this value nor its views mutate any file.
struct BatchRenameOptions: Equatable, Sendable {
    enum Mode: String, CaseIterable, Sendable { case add = "Add Text", replace = "Replace Text", number = "Name and Number" }

    var steps: [BatchRenameStep] = [BatchRenameStep()]

    init(mode: Mode = .add, prefix: String = "", suffix: String = "", find: String = "", replacement: String = "",
         base: String = "Item", separator: String = " ", start: Int = 1, digits: Int = 3, preserveExtension: Bool = true) {
        self.base = base
        self.separator = separator
        var first = BatchRenameStep()
        first.prefix = prefix
        first.suffix = suffix
        first.find = find
        first.replacement = replacement
        first.start = start
        first.digits = digits
        first.preserveExtension = preserveExtension
        switch mode {
        case .add: first.mode = .add
        case .replace: first.mode = .replace
        case .number:
            first.mode = .template
            first.templatePattern = "\(base)\(separator){counter}"
        }
        self.steps = [first]
    }

    // Backward-compatible single-step accessors used by ZIP/verification callers.
    var mode: Mode {
        get {
            switch steps.first?.mode ?? .add {
            case .add: .add
            case .replace: .replace
            case .template: .number
            case .changeCase, .extensionChange: .add
            }
        }
        set {
            ensureFirstStep()
            switch newValue {
            case .add: steps[0].mode = .add
            case .replace: steps[0].mode = .replace
            case .number:
                steps[0].mode = .template
                steps[0].templatePattern = "\(base)\(separator){counter}"
            }
        }
    }
    var prefix: String {
        get { steps.first?.prefix ?? "" }
        set { ensureFirstStep(); steps[0].prefix = newValue }
    }
    var suffix: String {
        get { steps.first?.suffix ?? "" }
        set { ensureFirstStep(); steps[0].suffix = newValue }
    }
    var find: String {
        get { steps.first?.find ?? "" }
        set { ensureFirstStep(); steps[0].find = newValue }
    }
    var replacement: String {
        get { steps.first?.replacement ?? "" }
        set { ensureFirstStep(); steps[0].replacement = newValue }
    }
    var base = "Item"
    var separator = " "
    var start: Int {
        get { steps.first?.start ?? 1 }
        set { ensureFirstStep(); steps[0].start = newValue }
    }
    var digits: Int {
        get { steps.first?.digits ?? 3 }
        set { ensureFirstStep(); steps[0].digits = newValue }
    }
    var preserveExtension: Bool {
        get { steps.first?.preserveExtension ?? true }
        set { ensureFirstStep(); steps[0].preserveExtension = newValue }
    }

    private mutating func ensureFirstStep() {
        if steps.isEmpty { steps = [BatchRenameStep()] }
    }

    var rule: BatchRenameRule {
        let active = steps.filter(\.enabled).map(\.rule)
        if active.isEmpty { return .addText(prefix: "", suffix: "", preserveExtension: true) }
        if active.count == 1 { return active[0] }
        return .chain(active)
    }

    func preview(_ names: [BatchRenameName], referenceDate: Date = Date()) throws -> [BatchRenamePreviewRow] {
        try zip(names, rule.names(for: names, referenceDate: referenceDate)).enumerated().map { index, value in
            let changed = !value.0.name.utf8.elementsEqual(value.1.utf8)
            return .init(id: index, before: value.0.name, after: value.1,
                status: changed ? "Will rename" : "Unchanged", changed: changed)
        }
    }
}

struct BatchRenamePreviewRow: Identifiable, Sendable {
    let id: Int, before: String, after: String, status: String
    let changed: Bool
}

struct BatchRenameRuleFields: View {
    @Binding var options: BatchRenameOptions
    @ObservedObject var settings: BrowserSettings

    private static let tokenChips: [(label: String, token: String)] = [
        ("Original Name", "{name}"),
        ("Counter 001", "{counter:001}"),
        ("Today Date", "{date:yyyy-MM-dd}"),
        ("Modified Date", "{modified:yyyy-MM-dd}"),
        ("Folder Name", "{parent}")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(options.steps.count > 1 ? "Rename Pipeline (\(options.steps.count) Steps)" : "Rename Rule")
                    .interfaceFont(.headline)
                Spacer()
                Button("+ Add Step") {
                    var step = BatchRenameStep()
                    step.mode = .changeCase
                    options.steps.append(step)
                }
                .disabled(options.steps.count >= 8)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(options.steps.indices), id: \.self) { idx in
                        stepCard(index: idx)
                    }
                }
            }
            .frame(maxHeight: options.steps.count > 1 ? 230 : 155)
        }
    }

    @ViewBuilder
    private func stepCard(index: Int) -> some View {
        let stepBinding = Binding<BatchRenameStep>(
            get: { options.steps.indices.contains(index) ? options.steps[index] : BatchRenameStep() },
            set: { if options.steps.indices.contains(index) { options.steps[index] = $0 } }
        )
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if options.steps.count > 1 {
                    Toggle("", isOn: stepBinding.enabled).labelsHidden()
                    Text("Step \(index + 1)").interfaceFont(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }
                Picker("Rule", selection: stepBinding.mode) {
                    ForEach(BatchRenameStep.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                if options.steps.count > 1 {
                    Button {
                        if index > 0 { options.steps.swapAt(index, index - 1) }
                    } label: { Image(systemName: "chevron.up") }
                    .buttonStyle(.borderless).disabled(index == 0)
                    Button {
                        if index + 1 < options.steps.count { options.steps.swapAt(index, index + 1) }
                    } label: { Image(systemName: "chevron.down") }
                    .buttonStyle(.borderless).disabled(index + 1 >= options.steps.count)
                    Button {
                        options.steps.remove(at: index)
                    } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
                }
            }

            Group {
                switch stepBinding.wrappedValue.mode {
                case .add:
                    HStack {
                        TextField("Prefix", text: stepBinding.prefix)
                        TextField("Suffix", text: stepBinding.suffix)
                    }
                case .replace:
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            TextField(stepBinding.wrappedValue.useRegex ? "Regex pattern (e.g. IMG_(\\d+))" : "Find text",
                                      text: stepBinding.find)
                            Image(systemName: "arrow.right")
                            TextField(stepBinding.wrappedValue.useRegex ? "Replace ($1, $2…)" : "Replace with",
                                      text: stepBinding.replacement)
                        }
                        HStack(spacing: 14) {
                            Toggle("Regular Expression", isOn: stepBinding.useRegex)
                            if stepBinding.wrappedValue.useRegex {
                                Toggle("Case Sensitive", isOn: stepBinding.caseSensitive)
                            }
                        }
                        .interfaceFont(.caption)
                    }
                case .changeCase:
                    Picker("Case Style", selection: stepBinding.caseStyle) {
                        ForEach(BatchRenameRule.CaseStyle.allCases, id: \.self) { style in
                            Text(style.rawValue).tag(style)
                        }
                    }
                    .frame(maxWidth: 240)
                case .template:
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            TextField("Pattern (e.g. {parent}_{counter:001}_{name})", text: stepBinding.templatePattern)
                            HStack(spacing: 4) {
                                Text("Start").interfaceFont(.caption).foregroundStyle(.secondary)
                                TextField("1", value: stepBinding.start, format: .number.grouping(.never)).frame(width: 54)
                                Text("Step").interfaceFont(.caption).foregroundStyle(.secondary)
                                TextField("1", value: stepBinding.step, format: .number.grouping(.never)).frame(width: 44)
                            }
                        }
                        HStack(spacing: 6) {
                            Text("Insert:").interfaceFont(.caption).foregroundStyle(.secondary)
                            ForEach(Self.tokenChips, id: \.token) { chip in
                                Button(chip.label) {
                                    stepBinding.wrappedValue.templatePattern += chip.token
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                case .extensionChange:
                    HStack(spacing: 10) {
                        Picker("Extension", selection: stepBinding.extensionAction) {
                            ForEach(BatchRenameStep.ExtensionAction.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 320)
                        if stepBinding.wrappedValue.extensionAction == .replace {
                            TextField("New ext (e.g. md)", text: stepBinding.newExtension)
                                .frame(width: 140)
                        }
                    }
                }
            }
            .textFieldStyle(ToolTextEntryStyle())
            .opacity(stepBinding.wrappedValue.enabled ? 1 : 0.45)

            if stepBinding.wrappedValue.mode != .extensionChange {
                HStack {
                    Toggle("Keep file extensions", isOn: stepBinding.preserveExtension)
                    Spacer()
                    if index == options.steps.count - 1 {
                        Text("Rules run top-to-bottom in captured order").interfaceFont(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(10)
        .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct BatchRenamePreviewTable: View {
    let rows: [BatchRenamePreviewRow]
    @Binding var selection: Set<Int>
    var body: some View {
        Table(rows, selection: $selection) {
            TableColumn("Before") { Text($0.before).lineLimit(1).truncationMode(.middle).help($0.before) }
                .width(min: 160, ideal: 280)
            TableColumn("After") {
                Text($0.after).foregroundStyle($0.changed ? Color.primary : Color.secondary)
                    .lineLimit(1).truncationMode(.middle).help($0.after)
            }.width(min: 160, ideal: 280)
            TableColumn("Result") {
                Text($0.status)
                    .interfaceFont(.caption)
                    .foregroundStyle($0.changed ? InterfaceStatusTone.success.textColor : Color.secondary)
            }.width(95)
        }.scrollContentBackground(.hidden).alternatingRowBackgrounds(.disabled)
    }
}
