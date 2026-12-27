import SwiftUI

struct OnboardingLoginView: View {
    let onAuthenticated: (StoredCredentials, UserResponseDTO, APIKeyCapabilities, StorageSummary?) -> Void

    @State private var serverAddress = ""
    @State private var authMode: AuthMode = .sessionToken
    @State private var email = ""
    @State private var password = ""
    @State private var apiKey = ""

    @State private var isConnecting = false
    /// Where the typed address was reached. Over http only once the person has agreed to it.
    @State private var server: URL?
    /// Reached over http, and waiting for the person to agree.
    @State private var httpServer: URL?
    @State private var errorTitle: String?
    @State private var errorDetail: String?

    private var canSubmit: Bool {
        guard !isConnecting, (try? ImmichAPIClient.normalizeServerURL(serverAddress)) != nil else { return false }
        switch authMode {
        case .sessionToken:
            return !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !password.isEmpty
        case .apiKey:
            return !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            field("Server Address") { TextField("Server Address", text: $serverAddress, prompt: Text(verbatim: "photos.example.com")) }

            Picker("Sign-In Method", selection: $authMode) {
                ForEach(AuthMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: .infinity)

            if authMode == .sessionToken {
                field("Email") { TextField("Email", text: $email, prompt: Text(verbatim: "you@example.com")) }
                field("Password") { SecureField("Password", text: $password) }
            } else {
                field("API Key") { SecureField("API Key", text: $apiKey) }
                Text(APIKeyCapabilities.signInNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let errorTitle {
                VStack(alignment: .leading, spacing: 3) {
                    Text(errorTitle)
                        .fontWeight(.semibold)
                        .foregroundStyle(.red)
                    if let errorDetail {
                        Text(errorDetail)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                submit()
            } label: {
                Text(isConnecting ? "Connecting…" : "Sign In")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!canSubmit)
            .keyboardShortcut(.defaultAction)
        }
        .disabled(isConnecting)
        .frame(width: 320)
        .padding(40)
        .frame(minWidth: 560, maxWidth: .infinity, minHeight: 500, maxHeight: .infinity)
        .onChange(of: serverAddress) {
            server = nil
            clearError()
        }
        .onChange(of: authMode) { clearError() }
        .alert(
            "Use HTTP for This Server?",
            isPresented: Binding(get: { httpServer != nil }, set: { if !$0 { httpServer = nil } }),
            presenting: httpServer
        ) { url in
            Button("Use HTTP") {
                server = url
                submit()
            }
            Button("Cancel", role: .cancel) {}
        } message: { url in
            Text("HTTPS didn't work, but \(ImmichAPIClient.displayServerURL(from: url)) did. HTTP isn't encrypted, so others on the same network could see your sign-in and photos.")
        }
    }

    private func field(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            content()
                .textFieldStyle(.plain)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private func clearError() {
        errorTitle = nil
        errorDetail = nil
    }

    private func submit() {
        guard canSubmit else { return }
        clearError()
        isConnecting = true
        Task {
            await connect()
            isConnecting = false
        }
    }

    private func connect() async {
        let client = ImmichAPIClient()
        if server == nil {
            do {
                let found = try await client.findServer(serverAddress)
                guard found.scheme == "https" else {
                    httpServer = found
                    return
                }
                server = found
            } catch {
                errorTitle = "Can't Reach the Server"
                errorDetail = error.localizedDescription
                return
            }
        }
        guard let baseURL = server else { return }

        do {
            let credentials: StoredCredentials
            let user: UserResponseDTO
            var capabilities: APIKeyCapabilities = .full

            switch authMode {
            case .sessionToken:
                let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
                let loginResp = try await client.login(baseURL: baseURL, email: cleanEmail, password: password)
                let draftCreds = StoredCredentials(
                    serverURL: baseURL,
                    authMode: .sessionToken,
                    secret: loginResp.accessToken,
                    userEmail: loginResp.userEmail ?? cleanEmail,
                    userName: loginResp.name,
                    userId: loginResp.userId
                )
                await client.setCredentials(draftCreds)
                user = try await client.fetchCurrentUser()
                credentials = StoredCredentials(
                    serverURL: baseURL,
                    authMode: .sessionToken,
                    secret: loginResp.accessToken,
                    userEmail: user.email,
                    userName: user.name,
                    userId: user.id
                )

            case .apiKey:
                let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                let draftCreds = StoredCredentials(
                    serverURL: baseURL,
                    authMode: .apiKey,
                    secret: cleanKey,
                    userEmail: nil,
                    userName: nil,
                    userId: nil
                )
                await client.setCredentials(draftCreds)
                user = try await client.fetchCurrentUser()
                if let keyInfo = try? await client.fetchAPIKeyMe() {
                    capabilities = APIKeyCapabilities(
                        isRestricted: !keyInfo.permissions.contains("all"),
                        permissions: Set(keyInfo.permissions)
                    )
                }
                credentials = StoredCredentials(
                    serverURL: baseURL,
                    authMode: .apiKey,
                    secret: cleanKey,
                    userEmail: user.email,
                    userName: user.name,
                    userId: user.id
                )
            }

            let storage: StorageSummary?
            if let used = user.quotaUsageInBytes, let total = user.quotaSizeInBytes, total > 0 {
                storage = StorageSummary.fromQuota(used: used, total: total)
            } else if let serverStorage = try? await client.fetchServerStorage() {
                storage = StorageSummary.fromServer(serverStorage)
            } else {
                storage = nil
            }

            try KeychainManager.shared.save(credentials)
            onAuthenticated(credentials, user, capabilities, storage)
        } catch let apiError as ImmichAPIError {
            switch apiError {
            case .unauthorized, .forbidden:
                errorTitle = authMode == .apiKey ? "Invalid API Key" : "Invalid Email or Password"
            default:
                errorTitle = "Authentication Failed"
            }
            errorDetail = apiError.localizedDescription
        } catch {
            errorTitle = "Authentication Failed"
            errorDetail = error.localizedDescription
        }
    }
}
