import SwiftUI
import VerodromeKit

struct LoginView: View {
    /// Closes the sheet this is in when it adds another account.
    var onSuccess: () -> Void = {}
    @EnvironmentObject private var account: AccountStore
    @State private var serverURL = ""
    @State private var username = ""
    @State private var password = ""
    @State private var isConnecting = false
    @State private var showError = false
    @State private var errorMessage = ""
    @State private var errorTitle = "Connection Failed"
    @State private var detectedAPI: ApiType?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Server URL", text: $serverURL)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .onChange(of: serverURL) { _, newValue in
                            detectedAPI = account.detectApiType(for: newValue)
                        }

                    if let detectedAPI {
                        LabeledContent("Detected API") {
                            Text(detectedAPI.displayName).foregroundStyle(.secondary)
                        }
                    }

                    TextField("Username", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    SecureField("Password or API key", text: $password)
                } header: {
                    Text("Connect to your library")
                } footer: {
                    Text("Verodrome works with Subsonic-compatible servers including Navidrome and Ampache. On Navidrome you can use an API key instead of your password, and leave the username empty.")
                }

                Section {
                    Button { connect() } label: {
                        HStack {
                            Spacer()
                            if isConnecting { ProgressView().padding(.trailing, 8) }
                            Text(isConnecting ? "Connecting…" : "Connect").fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .disabled(isConnecting || serverURL.isEmpty || (username.isEmpty && !hasApiKey))
                }
            }
            .navigationTitle("Welcome")
            .alert(errorTitle, isPresented: $showError) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage)
            }
            .onAppear {
                if let creds = account.credentials {
                    serverURL = creds.serverURL
                    username = creds.username
                } else if let prefill = account.loginPrefill {
                    serverURL = prefill.serverURL
                    username = prefill.username
                }
                if let message = account.consumeLastError() {
                    errorTitle = "Signed Out"
                    errorMessage = message
                    showError = true
                }
            }
        }
    }

    /// A Navidrome API key says whose it is, so the username can stay empty.
    private var hasApiKey: Bool {
        LoginCredentials.isApiKey(password.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func connect() {
        isConnecting = true
        Task {
            do {
                try await account.login(serverURL: serverURL, username: username, password: password)
                onSuccess()
            } catch {
                errorTitle = "Connection Failed"
                errorMessage = error.localizedDescription
                showError = true
            }
            isConnecting = false
        }
    }
}
