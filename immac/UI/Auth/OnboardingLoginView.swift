import SwiftUI

struct OnboardingLoginView: View {
    let onAuthenticated: (StoredCredentials, UserResponseDTO, APIKeyCapabilities, StorageSummary?) -> Void

    @State private var serverAddress: String = ""
    @State private var authMode: AuthMode = .sessionToken
    @State private var email: String = ""
    @State private var password: String = ""
    @State private var apiKey: String = ""

    @State private var isConnecting: Bool = false
    @State private var pingSucceeded: Bool = false
    @State private var pingedServerURL: URL?
    @State private var stepStatus: String?
    @State private var errorTitle: String?
    @State private var errorDetail: String?

    private var normalizedPreview: String? {
        let trimmed = serverAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let normalized = try? ImmichAPIClient.normalizeServerURL(trimmed) else { return nil }
        return normalized.absoluteString
    }

    private var canSubmit: Bool {
        guard !isConnecting, normalizedPreview != nil else { return false }
        switch authMode {
        case .sessionToken:
            return !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !password.isEmpty
        case .apiKey:
            return !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(nsColor: .windowBackgroundColor),
                    Color.accentColor.opacity(0.08),
                    Color(nsColor: .controlBackgroundColor)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            VStack(spacing: 24) {
                VStack(spacing: 10) {
                    Image(systemName: "photo.stack.fill")
                        .font(.system(size: 46))
                        .foregroundStyle(
                            LinearGradient(
                                colors: [.blue, .cyan, .teal],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .symbolRenderingMode(.hierarchical)

                    Text("immac")
                        .font(.system(size: 28, weight: .semibold, design: .rounded))

                    Text("Connect to your self-hosted Immich server")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                            Text("Server Address")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)

                            TextField("https://photos.example.com", text: $serverAddress)
                                .textFieldStyle(.plain)
                                .font(.body)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 9)
                                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .onChange(of: serverAddress) { _, _ in
                                    pingSucceeded = false
                                    pingedServerURL = nil
                                    errorTitle = nil
                                    errorDetail = nil
                                }

                            if let preview = normalizedPreview {
                                HStack(spacing: 5) {
                                    Image(systemName: pingSucceeded ? "checkmark.circle.fill" : "link")
                                        .font(.caption2)
                                        .foregroundStyle(pingSucceeded ? .green : .secondary)
                                    Text(preview)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }

                        Picker("Sign-In Method", selection: $authMode) {
                            ForEach(AuthMode.allCases) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .onChange(of: authMode) { _, _ in
                            errorTitle = nil
                            errorDetail = nil
                        }

                        if authMode == .sessionToken {
                            VStack(alignment: .leading, spacing: 10) {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text("Email")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.secondary)
                                    TextField("you@example.com", text: $email)
                                        .textFieldStyle(.plain)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 9)
                                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }
                                VStack(alignment: .leading, spacing: 5) {
                                    Text("Password")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.secondary)
                                    SecureField("Password", text: $password)
                                        .textFieldStyle(.plain)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 9)
                                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                        .onSubmit {
                                            if canSubmit { Task { await connect() } }
                                        }
                                }
                            }
                        } else {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("API Key")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                SecureField("Paste Immich API key", text: $apiKey)
                                    .textFieldStyle(.plain)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 9)
                                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .onSubmit {
                                        if canSubmit { Task { await connect() } }
                                    }
                                Text("Sent strictly via the x-api-key header and stored in macOS Keychain.")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                Label {
                                    Text(APIKeyCapabilities.signInNote)
                                        .fixedSize(horizontal: false, vertical: true)
                                } icon: {
                                    Image(systemName: "info.circle")
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.top, 4)
                            }
                        }

                        if let stepStatus, isConnecting {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text(stepStatus)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.top, 2)
                        }

                        if let errorTitle {
                            VStack(alignment: .leading, spacing: 3) {
                                Label(errorTitle, systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.red)
                                if let errorDetail, !errorDetail.isEmpty {
                                    Text(errorDetail)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }

                        HStack(spacing: 10) {
                            Button("Test Server") {
                                Task { await testPingOnly() }
                            }
                            .buttonStyle(.bordered)
                            .disabled(isConnecting || normalizedPreview == nil)

                            Spacer()

                            Button {
                                Task { await connect() }
                            } label: {
                                Text(isConnecting ? "Connecting…" : "Sign In")
                                    .frame(minWidth: 96)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!canSubmit)
                            .keyboardShortcut(.defaultAction)
                        }
                        .padding(.top, 4)
                    }
                    .padding(24)
                    .frame(width: 440)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08))
                    )
            }
            .padding(40)
        }
        .frame(minWidth: 560, minHeight: 500)
    }

    private func testPingOnly() async {
        errorTitle = nil
        errorDetail = nil
        pingSucceeded = false
        let baseURL: URL
        do {
            baseURL = try ImmichAPIClient.normalizeServerURL(serverAddress)
        } catch {
            errorTitle = "Invalid Server Address"
            errorDetail = error.localizedDescription
            return
        }

        isConnecting = true
        stepStatus = "Checking server reachability…"
        defer { isConnecting = false; stepStatus = nil }

        let client = ImmichAPIClient()
        do {
            let ping = try await client.pingServer(baseURL: baseURL)
            if ping.res.lowercased() == "pong" {
                pingSucceeded = true
                pingedServerURL = baseURL
            } else {
                errorTitle = "Unexpected Ping Response"
                errorDetail = "Received \"\(ping.res)\" instead of \"pong\"."
            }
        } catch {
            errorTitle = "Server Unreachable"
            errorDetail = error.localizedDescription
        }
    }

    private func connect() async {
        errorTitle = nil
        errorDetail = nil
        let baseURL: URL
        do {
            baseURL = try ImmichAPIClient.normalizeServerURL(serverAddress)
        } catch {
            errorTitle = "Invalid Server Address"
            errorDetail = error.localizedDescription
            return
        }

        isConnecting = true
        defer { isConnecting = false; stepStatus = nil }

        let client = ImmichAPIClient()

        // Step 1: Verify server reachability via public GET /api/server/ping
        if !pingSucceeded || pingedServerURL != baseURL {
            stepStatus = "Step 1 of 2: Verifying server reachability…"
            do {
                let ping = try await client.pingServer(baseURL: baseURL)
                guard ping.res.lowercased() == "pong" else {
                    errorTitle = "Server Check Failed"
                    errorDetail = "Expected \"pong\" from /api/server/ping, got \"\(ping.res)\"."
                    return
                }
                pingSucceeded = true
                pingedServerURL = baseURL
            } catch {
                errorTitle = "Server Unreachable"
                errorDetail = error.localizedDescription
                return
            }
        }

        // Step 2: Authenticate with selected mode
        stepStatus = "Step 2 of 2: Authenticating credentials…"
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
