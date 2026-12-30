import SwiftUI

extension Color {
    /// The green of the Mac app, for links and symbols.
    static let mark = Color(uiColor: UIColor { t in
        t.userInterfaceStyle == .dark ? UIColor(red: 0.42, green: 0.77, blue: 0.73, alpha: 1) : UIColor(red: 0.09, green: 0.40, blue: 0.37, alpha: 1)
    })
    /// Behind white text.
    static let fill = Color(uiColor: UIColor { t in
        t.userInterfaceStyle == .dark ? UIColor(red: 0.14, green: 0.46, blue: 0.43, alpha: 1) : UIColor(red: 0.09, green: 0.40, blue: 0.37, alpha: 1)
    })
}

/// Stays until an expert has checked the encryption, as in the Mac app.
struct TrialNote: View {
    var body: some View {
        Label("Trial version. Put in only secrets that you could replace, and keep them in 1Password too.", systemImage: "info.circle")
            .font(.footnote).foregroundStyle(.secondary)
    }
}

struct Problem: View {
    let text: String
    var body: some View { Label(text, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(.subheadline) }
}
