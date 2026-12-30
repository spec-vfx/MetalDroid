import MetalDroidCore
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @ViewState private var choosing: Tool?

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Picker("Appearance", selection: $model.settings.appearance) {
                    Text("System").tag("system"); Text("Light").tag("light"); Text("Dark").tag("dark")
                }
                Picker("Console history", selection: $model.settings.consoleLineLimit) {
                    ForEach([2000, 5000, 20000], id: \.self) { Text("\($0) lines").tag($0) }
                }
                if let d = model.dataDirectory { Button("Show Data Folder") { NSWorkspace.shared.open(d) }.buttonStyle(FlatButton()) }
            }
            Section("Tools") {
                ForEach(Tool.allCases) { t in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(t.rawValue).font(.ui(13, .medium))
                            Spacer()
                            Text(model.toolPaths[t] != nil ? "Installed" : t.isRequired ? "Missing" : "Not installed").foregroundStyle(Color.muted)
                            Button("Locate…") { choosing = t }.buttonStyle(FlatButton())
                        }
                        Text(model.toolPaths[t]?.path ?? t.purpose).foregroundStyle(Color.muted).textSelection(.enabled)
                        if model.toolPaths[t] == nil, let c = t.installCommand {
                            HStack { Text(c).font(.system(size: 12, design: .monospaced)).textSelection(.enabled); Spacer(); CopyButton(text: c) }
                        }
                        if model.settings.toolPaths[t.rawValue] != nil {
                            Button("Use Default Location") { model.settings.toolPaths[t.rawValue] = nil }.buttonStyle(FlatButton())
                        }
                    }
                }
                Button("Check Again") { model.refreshTools() }.buttonStyle(FlatButton())
            }
        }
        .formStyle(.grouped).scrollContentBackground(.hidden).background(Color.paper).font(.ui(12))
        .frame(width: 520, height: 520)
        .fileImporter(isPresented: .init(get: { choosing != nil }, set: { if !$0 { choosing = nil } }), allowedContentTypes: [.item]) { [choosing] r in
            if case .success(let u) = r, let t = choosing { model.settings.toolPaths[t.rawValue] = u.path }
        }
    }
}
