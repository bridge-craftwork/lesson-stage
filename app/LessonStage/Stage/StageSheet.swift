import SwiftUI

/// "Present to the class": pair with a Bridge Classroom class session using the
/// code from the teacher console's 📱 Pair iPad… button. While live, students' class
/// pages show this lesson, its page, the ink and the zoom.
struct StageSheet: View {
    @Environment(StagePresenter.self) private var presenter
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var showsServer = false
    @FocusState private var codeFocused: Bool

    var body: some View {
        @Bindable var link = presenter.link
        NavigationStack {
            Form {
                Section {
                    switch presenter.link.status {
                    case .live:
                        Label("Live to the class", systemImage: "dot.radiowaves.left.and.right")
                            .foregroundStyle(.red)
                            .font(.headline)
                        Text("Students see the lesson you're showing, the page in view, your marks and your zoom.")
                            .foregroundStyle(.secondary)
                        if let busy = presenter.busy { Label(busy, systemImage: "arrow.up.circle") }
                        Button("Stop presenting", role: .destructive) {
                            presenter.stop()
                            dismiss()
                        }
                        .accessibilityIdentifier("stageStop")
                    default:
                        TextField("Pairing code", text: $code)
                            .keyboardType(.numberPad)
                            .font(.system(size: 34, weight: .bold, design: .rounded).monospacedDigit())
                            .focused($codeFocused)
                            .accessibilityIdentifier("stageCode")
                            .onChange(of: code) { _, new in code = String(new.filter(\.isNumber).prefix(6)) }
                        Button(presenter.link.status == .connecting ? "Joining…" : "Join class") {
                            presenter.start(code: code)
                        }
                        .disabled(code.count != 6 || presenter.link.status == .connecting)
                        .accessibilityIdentifier("stageJoin")
                        if case .failed(let message) = presenter.link.status {
                            Text(message).foregroundStyle(.red)
                        }
                    }
                    if let error = presenter.lastError {
                        Text(error).foregroundStyle(.red)
                    }
                } header: {
                    Text("Present to the class")
                } footer: {
                    if presenter.link.status != .live {
                        Text("In Bridge Classroom's teacher console, click 📱 Pair iPad… for a code.")
                    }
                }

                Section {
                    DisclosureGroup("Server", isExpanded: $showsServer) {
                        TextField("Server", text: $link.server)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.callout.monospaced())
                        Button("Reset to Bridge Classroom") { link.server = StageLink.defaultServer }
                    }
                }
            }
            .navigationTitle("Present")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                if presenter.link.status != .live {
                    code = presenter.link.code
                    codeFocused = true
                }
            }
            .onChange(of: presenter.link.status) { _, status in
                if status == .live { dismiss() }
            }
        }
    }
}
