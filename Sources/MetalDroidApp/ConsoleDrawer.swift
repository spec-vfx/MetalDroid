import MetalDroidCore
import SwiftUI

struct ConsoleDrawer: View {
    let session: VMSession
    @ViewState private var tab = LogSource.host
    @ViewState private var filter = ""
    @ViewState private var errorsOnly = false
    @ViewState private var command = ""

    var body: some View {
        let regex = filter.isEmpty ? nil : try? NSRegularExpression(pattern: filter, options: .caseInsensitive)
        let invalid = !filter.isEmpty && regex == nil
        let shown = session.lines.filter { l in
            l.source == tab && (!errorsOnly || l.severity == .error)
                && (regex.map { $0.firstMatch(in: l.text, range: NSRange(l.text.startIndex..., in: l.text)) != nil } ?? true)
        }
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                HStack {
                    Picker("Source", selection: $tab) { ForEach(LogSource.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                        .pickerStyle(.segmented).labelsHidden()
                    IconButton(title: "Copy shown lines", symbol: "doc.on.doc") { copyToClipboard(shown.map(\.text).joined(separator: "\n")) }
                    IconButton(title: "Clear this tab", symbol: "trash") { session.clearLog(tab) }
                }
                HStack {
                    TextField("Filter", text: $filter, prompt: Text("Filter with a regular expression")).textFieldStyle(.plain)
                        .font(.system(size: 12, design: .monospaced)).padding(.horizontal, 8).frame(height: 26)
                        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(invalid ? Color.alarm : .hairline) }
                    Toggle("Errors only", isOn: $errorsOnly).toggleStyle(.checkbox).font(.ui(12))
                }
                if invalid { Text("That isn't a valid regular expression, so nothing is filtered.").font(.ui(11)).foregroundStyle(Color.alarm).frame(maxWidth: .infinity, alignment: .leading) }
            }.padding(10)
            Hairline()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(shown) { l in
                        Text(l.text.isEmpty ? " " : l.text).font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(l.severity == .error ? Color.alarm : l.severity == .warning ? .ink : .muted)
                            .fontWeight(l.severity == .warning ? .medium : .regular)
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.padding(10)
            }
            .defaultScrollAnchor(.bottom)
            .overlay { if shown.isEmpty { Text(emptyText).font(.ui(12)).foregroundStyle(Color.muted).multilineTextAlignment(.center).padding() } }
            if tab == .adb {
                Hairline()
                TextField("ADB shell command", text: $command, prompt: Text(session.adbConnected ? "Run a command in adb shell" : "Available once ADB connects")).textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced)).padding(10).disabled(!session.adbConnected)
                    .onSubmit { let c = command.trimmingCharacters(in: .whitespaces); if !c.isEmpty { session.runShell(c); command = "" } }
            }
        }
        .background(Color.paper)
    }

    private var emptyText: String {
        if !filter.isEmpty || errorsOnly { return "No lines match" }
        switch tab {
        case .serial: return "Kernel and init output appears here"
        case .host: return "Messages from MetalDroid and the hypervisor appear here"
        case .logcat: return "Android's log appears here once it has booted"
        case .adb: return "Command output appears here"
        }
    }
}
