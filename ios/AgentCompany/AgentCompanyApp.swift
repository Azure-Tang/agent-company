import SwiftUI
import WebKit

@main @MainActor
struct AgentCompanyApp: App {
    @StateObject private var session = CompanySession()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            CompanyView(session: session)
                .preferredColorScheme(.dark)
                .tint(Palette.accent)
                .task {
                    // The hosted XCTest bundle uses its own isolated sessions.
                    if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
                        session.start()
                    }
                }
                .onChange(of: scenePhase) { _, phase in session.sceneChanged(phase) }
        }
    }
}

private enum Palette {
    static let background = Color(red: 0.043, green: 0.055, blue: 0.078)
    static let panel = Color(red: 0.067, green: 0.086, blue: 0.133)
    static let border = Color(red: 0.145, green: 0.188, blue: 0.278)
    static let accent = Color(red: 0.388, green: 0.40, blue: 0.945)
    static let mint = Color(red: 0.19, green: 0.86, blue: 0.66)
}

private struct CompanyView: View {
    @ObservedObject var session: CompanySession
    @State private var showingAccount = false

    var body: some View {
        ZStack {
            Palette.background.ignoresSafeArea()
            if let view = session.webView {
                VStack(spacing: 0) {
                    connectionBar
                    WebCanvas(view: view)
                        .id(ObjectIdentifier(view))
                        .overlay {
                            if session.phase == .loading {
                                Palette.background.overlay { progress("正在打开控制台") }
                            }
                        }
                }
            } else if session.phase == .authenticating {
                progress("正在验证连接")
            } else if session.phase == .failed {
                ContentUnavailableView {
                    Label("暂时无法打开公司", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(session.notice ?? "")
                } actions: {
                    Button("重试") { session.connect() }.buttonStyle(.borderedProminent)
                    Button("返回连接设置") { session.disconnect() }
                }
            } else {
                ConnectionForm(session: session)
            }
        }
        .confirmationDialog("退出将清除本机令牌和网页会话，包括未发送的草稿。",
                            isPresented: $showingAccount, titleVisibility: .visible) {
            Button("切换公司", role: .destructive) { session.disconnect(changeSite: true) }
            Button("退出登录", role: .destructive) { session.disconnect() }
            Button("取消", role: .cancel) {}
        }
    }

    private func progress(_ text: String) -> some View {
        VStack(spacing: 18) {
            ProgressView().controlSize(.large)
            Text(text).font(.headline)
            Text(session.address).font(.footnote).foregroundStyle(.secondary)
            Button("取消连接") { session.disconnect() }.buttonStyle(.bordered)
        }
        .padding()
    }

    private var connectionBar: some View {
        let offline = session.phase == .offline
        return HStack(spacing: 8) {
            Image(systemName: offline ? "wifi.slash" : "lock.shield")
                .foregroundStyle(offline ? Color.orange : Palette.mint)
            Text(session.address)
                .lineLimit(1)
                .truncationMode(.middle)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if session.syncing {
                ProgressView().controlSize(.small)
            } else if session.phase != .loading {
                Button { session.sync() } label: {
                    if offline {
                        Text("重试").font(.subheadline.bold()).foregroundStyle(.orange)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .frame(minWidth: 40, minHeight: 44)
                .accessibilityLabel(offline ? "重试连接" : "同步公司状态")
            }
            Button { showingAccount = true } label: {
                Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
            }
            .accessibilityLabel("切换公司或退出登录")
        }
        .padding(.leading, 14)
        .foregroundStyle(.white)
        .background(Palette.background)
    }
}

private struct ConnectionForm: View {
    @ObservedObject var session: CompanySession
    @FocusState private var field: Field?
    private enum Field { case address, token }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 8) {
                    Image("app-icon")
                        .resizable().frame(width: 68, height: 68)
                        .padding(.leading, -4).accessibilityHidden(true)
                    Text("Agent Company").font(.title.bold())
                    Text("连接公司，查看进度与待拍板事项。")
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 18) {
                    Label("公司地址", systemImage: "network").font(.subheadline.bold())
                    TextField("https://company.example.com", text: $session.address)
                        .keyboardType(.URL)
                        .focused($field, equals: .address)
                        .submitLabel(.next)
                        .onSubmit { field = .token }
                        .accessibilityLabel("公司地址")
                    Divider()
                    Label("访问令牌", systemImage: "key").font(.subheadline.bold())
                    SecureField("未开启认证时可留空", text: $session.token)
                        .focused($field, equals: .token)
                        .submitLabel(.go)
                        .onSubmit { connect() }
                        .accessibilityLabel("访问令牌")
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(20)
                .background(Palette.panel, in: .rect(cornerRadius: 20))
                .overlay { RoundedRectangle(cornerRadius: 20).stroke(Palette.border) }
                VStack(alignment: .leading, spacing: 14) {
                    if let notice = session.notice {
                        Label(notice, systemImage: "exclamationmark.circle")
                            .font(.subheadline).foregroundStyle(.orange)
                    }
                    Button(action: connect) {
                        Label(session.notice == nil ? "连接公司" : "重新连接", systemImage: "arrow.right")
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.roundedRectangle(radius: 14))
                    .disabled(session.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Label("令牌仅保存在本机钥匙串。切换公司或退出时会清除。", systemImage: "lock.shield")
                        .font(.footnote).foregroundStyle(.secondary)
                    #if targetEnvironment(simulator)
                    Text("模拟器可用 http://127.0.0.1:4310 连接本机测试服务。")
                        .font(.footnote).foregroundStyle(.secondary)
                    #endif
                }
            }
            .frame(maxWidth: 440)
            .padding(.horizontal, 24)
            .padding(.vertical, 48)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background {
            RadialGradient(colors: [Palette.accent.opacity(0.22), .clear],
                           center: .topLeading, startRadius: 0, endRadius: 420).ignoresSafeArea()
        }
    }

    private func connect() {
        field = nil
        session.connect()
    }
}

private struct WebCanvas: UIViewRepresentable {
    let view: WKWebView
    func makeUIView(context: Context) -> WKWebView { view }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
