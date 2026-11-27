import SwiftUI

struct RootView: View {
    @AppStorage("serverURL") private var serverURL = ""
    @AppStorage("source") private var source = Source.server

    var body: some View {
        Group {
            if let api = Server.make(serverURL, source: source) {
                // A new address or source rebuilds the tabs, so their polls
                // follow it instead of the task they started with.
                let key = source.rawValue + "|" + serverURL
                TabView {
                    Tab("Overview", systemImage: "gauge.with.dots.needle.50percent") {
                        OverviewView(api: api).id(key)
                    }
                    Tab("Sessions", systemImage: "bolt.fill") {
                        SessionsView(api: api).id(key)
                    }
                    Tab("Statistics", systemImage: "chart.bar.fill") {
                        StatsView(api: api).id(key)
                    }
                    Tab("Settings", systemImage: "gearshape.fill") {
                        SettingsView()
                    }
                }
            } else {
                OnboardingView()
            }
        }
        .onChange(of: serverURL, initial: true) { mirror() }
        .onChange(of: source) { mirror() }
    }

    private func mirror() {
        WidgetBridge.mirror(serverURL: serverURL, source: source)
    }
}

struct OnboardingView: View {
    @AppStorage("serverURL") private var serverURL = ""
    @AppStorage("source") private var source = Source.server

    @State private var draft = ""
    @State private var choice = Source.server
    @State private var result: SettingsView.TestResult?
    @State private var testing = false

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            AppIconImage()
            Text("WallConnectorLog")
                .font(.largeTitle.bold())
            Picker("Source", selection: $choice) {
                Text("Server").tag(Source.server)
                Text("Wall Connector").tag(Source.wallConnector)
            }
            .pickerStyle(.segmented)
            .onChange(of: choice) { result = nil }
            Text(intro)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            TextField(fieldTitle, text: $draft, prompt: Text(verbatim: example))
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(12)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                .onSubmit { connect() }
            Text(hint)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if case .failed(let message) = result {
                Label(message, systemImage: "xmark.circle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            Button(action: connect) {
                if testing {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    Text("Connect").frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.green)
            .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty || testing)
            Spacer()
            Spacer()
        }
        .padding(.horizontal, 24)
        .background(Color(.systemGroupedBackground))
    }

    private var intro: LocalizedStringKey {
        switch choice {
        case .server:
            "Your WallConnectorLog server logs the charger around the clock. The app is its phone-sized window."
        case .wallConnector:
            "Without a server the app reads the Wall Connector itself: what it is doing right now, its counters and the running charge. History comes with the server."
        }
    }

    private var fieldTitle: LocalizedStringKey {
        choice == .server ? "Server address" : "Wall Connector address"
    }

    private var example: String {
        choice == .server ? "10.0.1.11:4680" : "10.0.1.19"
    }

    private var hint: LocalizedStringKey {
        switch choice {
        case .server:
            "An address on your own network like 10.0.1.11:4680, or a name behind HTTPS. No server yet? Type demo to look around with sample data."
        case .wallConnector:
            "The Wall Connector's address on your own network, the one your router gave it. Type demo to look around with sample data."
        }
    }

    // The source is written first: with the old one still in place the tabs
    // would try the new address against the wrong kind of host.
    private func connect() {
        Task {
            testing = true
            defer { testing = false }
            result = await SettingsView.probe(draft, source: choice)
            if case .ok = result {
                source = choice
                serverURL = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }
}

// The compiled icon variant is the only way to the artwork: UIImage(named:
// "AppIcon") is nil, the bundle carries it as AppIcon60x60.
struct AppIconImage: View {
    var body: some View {
        if let image = AppIcon.image {
            Image(uiImage: image)
                .resizable()
                .frame(width: 84, height: 84)
                .clipShape(RoundedRectangle(cornerRadius: 84 * 0.2237, style: .continuous))
        }
    }
}
