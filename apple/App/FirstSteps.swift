import GluonCore
import SwiftUI

/// What is worth doing once after the vault was made, in any order or never. Kept by macOS beside the text size:
/// it says nothing about what is stored.
struct FirstSteps: RawRepresentable, Equatable {
    static let key = "firstSteps"
    enum Step: String, CaseIterable { case code, item, safari, chrome, move }

    var isHidden = false
    /// Done, or not wanted. Only for those that Gluon cannot see for itself.
    var ticked: Set<Step> = []

    init() {}
    init?(rawValue: String) {
        for word in rawValue.split(separator: " ") {
            if word == "hidden" { isHidden = true } else if let s = Step(rawValue: String(word)) { ticked.insert(s) }
        }
    }
    var rawValue: String { ((isHidden ? ["hidden"] : []) + ticked.map(\.rawValue).sorted()).joined(separator: " ") }

    @MainActor func isDone(_ s: Step, _ model: AppModel) -> Bool {
        switch s {
        case .code: !model.lacksCode
        case .item: !model.items.isEmpty
        case .safari, .chrome, .move: ticked.contains(s)
        }
    }
    @MainActor func left(_ model: AppModel) -> [Step] { Step.allCases.filter { !isDone($0, model) } }
}

/// Stands where an item would, only while none is chosen.
struct FirstStepsPage: View {
    @Environment(\.zoom) private var zoom
    let model: AppModel
    let desk: Desk
    @Binding var list: FirstSteps
    let openSettings: (SettingsTab) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text(L("First Steps")).styled(.heading, .semibold).accessibilityAddTraits(.isHeader)
                Text(L("Start with any of them. Gluon also works if you leave them for later.")).help().padding(.top, 4)
                VStack(spacing: 0) {
                    Hairline()
                    row(.code, L("Save a recovery code"), L("Makes a file that opens the vault if you forget your password")) { desk.begin(.recovery) }
                    row(.item, L("Add your first item"), L("You can also press ⌘N")) { desk.add() }
                    row(.safari, L("Use Gluon in Safari"), L("The steps are in Settings, under “Browsers”")) { openSettings(.browsers) }
                    row(.chrome, L("Use Gluon in Chrome"), L("The steps are in Settings, under “Browsers”")) { openSettings(.browsers) }
                    row(.move, L("Move from another app"), L("Choose items from a file that you exported")) { desk.begin(.importing) }
                }.padding(.top, 14)
                HStack {
                    Text(list.left(model).isEmpty ? L("Everything is done.") : L("If you do not need one, click its circle to mark it as done.")).help()
                    Spacer()
                    TextButton(L("Hide This List")) { list.isHidden = true }
                }.padding(.top, 14)
                Text(L("After that, you can bring it back from the “Vault” menu.")).help().padding(.top, 4)
            }
            .frame(maxWidth: 520 * zoom, alignment: .leading).padding(28).frame(maxWidth: .infinity)
        }
        .background(Color.page)
    }

    private func row(_ s: FirstSteps.Step, _ title: String, _ detail: String, act: @escaping () -> Void) -> some View {
        let done = list.isDone(s, model), byHand = [.safari, .chrome, .move].contains(s)
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button { if done { list.ticked.remove(s) } else { list.ticked.insert(s) } } label: {
                    Image(systemName: done ? "checkmark.circle.fill" : "circle").font(.system(size: 17 * zoom)).foregroundStyle(done ? Color.mark : .soft)
                        .frame(width: 26 * zoom, height: 32 * zoom).contentShape(.rect)
                }
                .buttonStyle(.plain).disabled(!byHand).accessibilityLabel(L("\(title), \(done ? L("Done") : L("Not done"))")).accessibilityHidden(!byHand)
                Button(action: act) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title).foregroundStyle(done ? Color.soft : .primary)
                            if !done { Text(detail).help() }
                        }
                        Spacer(minLength: 0)
                        if done { Text(L("Done")).styled(.callout).foregroundStyle(Color.soft) } else { Image(systemName: "chevron.right").foregroundStyle(Color.soft).accessibilityHidden(true) }
                    }.padding(.vertical, 9).contentShape(.rect)
                }
                .buttonStyle(.plain).disabled(desk.busy || done && !byHand)
            }
            Hairline()
        }
    }
}
