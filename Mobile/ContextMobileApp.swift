import SwiftUI
import Foundation

@main struct ContextMobileApp: App {
    @UIApplicationDelegateAdaptor(MobilePushDelegate.self) private var pushDelegate
    @StateObject private var model = MobileModel()
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            MobileLanguageRoot(model: model)
                .task { pushDelegate.model = model; model.setActive(phase == .active); await model.restoreConnection() }
                .onChange(of: phase) { _, value in
                    if value == .active { model.setActive(true) } else if value == .background { model.setActive(false) }
                }
        }
    }
}

/// Applies language and theme changes at once: `L10n` switches and screens rebuild with the new identity;
/// `MobileThemeStore` resolves Swiss Zinc, Nordic Mist, Midnight Slate, or automatic System mode.
struct MobileLanguageRoot: View {
    @ObservedObject var model: MobileModel
    @State private var language = L10n.language
    @State private var settings = false
    @Environment(\.colorScheme) private var systemScheme
    private let themeStore = MobileThemeStore.shared

    var body: some View {
        let resolvedTheme = themeStore.resolve(for: systemScheme)
        let palette = MobilePalette.palette(for: resolvedTheme)
        let pinnedScheme: ColorScheme? = themeStore.preference.fixedTheme.map { $0.isDark ? .dark : .light }
        MobileRoot(model: model, settings: $settings)
            .id(language)
            .environment(\.locale, language.locale)
            .environment(\.mobilePalette, palette)
            .tint(palette.accent)
            .preferredColorScheme(pinnedScheme)
            .sheet(isPresented: $settings) {
                MobileSettings(model: model, language: Binding(get: { language }, set: { value in
                    L10n.use(value)
                    UserDefaults.standard.set(value.rawValue, forKey: AppLanguage.preferenceKey)
                    language = value
                    model.uploadPush()
                }))
                .id(language)
                .environment(\.locale, language.locale)
                .environment(\.mobilePalette, palette)
                .tint(palette.accent)
                .preferredColorScheme(pinnedScheme)
            }
    }
}

struct MobileRoot: View {
    @ObservedObject var model: MobileModel
    @Binding var settings: Bool
    @State private var search = ""
    @State private var creatingChat = false
    @State private var destination: MobileChatDestination?
    @State private var path: [MobileChatDestination] = []
    @Environment(\.mobilePalette) private var palette
    private let themeStore = MobileThemeStore.shared

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if model.signedIn {
                    MobileChatList(model: model, search: $search)
                        .searchable(text: $search, prompt: L10n.text("Найти чат", "Find a chat"))
                        .refreshable { await model.refresh() }
                } else {
                    MobileSignIn(model: model)
                }
            }
            .navigationTitle(model.signedIn ? L10n.text("Чаты", "Chats") : "Switchboard")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(model.signedIn ? palette.sidebar : palette.canvas, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if model.signedIn {
                        Button { creatingChat = true } label: { Image(systemName: "square.and.pencil") }
                            .accessibilityLabel(L10n.text("Новый чат", "New chat")).accessibilityIdentifier("new-chat")
                            .disabled(model.devices.allSatisfy { $0.snapshot.projects.isEmpty })
                    } else {
                        Menu {
                            ForEach(MobileThemePreference.allCases) { option in
                                Button {
                                    themeStore.set(option)
                                } label: {
                                    if themeStore.preference == option {
                                        Label(option.title, systemImage: "checkmark")
                                    } else {
                                        Text(option.title)
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: palette.isDark ? "moon.fill" : "sun.max")
                        }
                        .accessibilityLabel(L10n.text("Тема оформления", "Appearance"))
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { settings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel(L10n.text("Настройки", "Settings")).accessibilityIdentifier("open-settings")
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { MobileAccountNotice(model: model) }
            .sheet(isPresented: $creatingChat) {
                MobileNewChatView(model: model) { command in
                    creatingChat = false
                    destination = MobileChatDestination(device: command.device, chat: command.chat)
                }
                .environment(\.mobilePalette, palette)
                .tint(palette.accent)
                .preferredColorScheme(themeStore.preference.fixedTheme.map { $0.isDark ? .dark : .light })
            }
            .onChange(of: model.pushRouteRevision) { _, _ in
                settings = false
                destination = nil
                path = model.pushRoute.map { [MobileChatDestination(device: $0.device, chat: $0.chat)] } ?? []
            }
            .onAppear {
                if let route = model.pushRoute { destination = MobileChatDestination(device: route.device, chat: route.chat) }
            }
            .navigationDestination(item: $destination) { target in
                MobileChatView(model: model, deviceID: target.device, chatID: target.chat)
            }
            .navigationDestination(for: MobileChatDestination.self) { target in
                MobileChatView(model: model, deviceID: target.device, chatID: target.chat)
            }
            #if targetEnvironment(simulator)
            // Visual checks: `-preview-new-chat` opens New chat once the fixtures are loaded.
            .onChange(of: model.signedIn) { _, value in
                if value && ProcessInfo.processInfo.arguments.contains("-preview-new-chat") { creatingChat = true }
            }
            .navigationDestination(isPresented: .constant(ProcessInfo.processInfo.arguments.contains("-preview-chat") && model.signedIn)) {
                if let device = model.devices.first, let chat = device.snapshot.chats.first {
                    MobileChatView(model: model, deviceID: device.id, chatID: chat.id)
                }
            }
            #endif
        }
    }
}

struct MobileSignIn: View {
    @ObservedObject var model: MobileModel
    @Environment(\.mobilePalette) private var palette

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(palette.accentWash)
                            .frame(width: 56, height: 56)
                            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(palette.border, lineWidth: 1))
                        Image(systemName: "macbook.and.iphone")
                            .font(.title2.weight(.medium))
                            .foregroundStyle(palette.accentDeep)
                    }
                    .accessibilityHidden(true)

                    Text(L10n.text("Твои проекты всегда рядом", "Your projects, wherever you are"))
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(palette.ink)
                        .multilineTextAlignment(.center)
                    Text(L10n.text("Подключись к той же учётной записи, что и Switchboard на Mac.", "Connect with the same account as Switchboard on your Mac."))
                        .font(.subheadline)
                        .foregroundStyle(palette.muted)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 20)

                VStack(alignment: .leading, spacing: 14) {
                    Text(L10n.text("Подключение", "Connection"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.muted)
                        .textCase(.uppercase)

                    VStack(spacing: 0) {
                        signInField(placeholder: "Supabase URL") {
                            TextField("Supabase URL", text: $model.url)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        Divider().overlay(palette.border)
                        signInField(placeholder: L10n.text("Публичный ключ", "Public key")) {
                            SecureField(L10n.text("Публичный ключ", "Public key"), text: $model.key)
                                .textInputAutocapitalization(.never)
                        }
                        Divider().overlay(palette.border)
                        signInField(placeholder: L10n.text("Почта", "Email")) {
                            TextField(L10n.text("Почта", "Email"), text: $model.email)
                                .keyboardType(.emailAddress)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        Divider().overlay(palette.border)
                        signInField(placeholder: L10n.text("Пароль", "Password")) {
                            SecureField(L10n.text("Пароль", "Password"), text: $model.password)
                        }
                    }
                    .background(palette.canvas, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(palette.border, lineWidth: 1))

                    let canConnect = !model.connecting && !model.url.isEmpty && !model.key.isEmpty
                    Button {
                        Task { await model.connect() }
                    } label: {
                        HStack(spacing: 8) {
                            Text(L10n.text("Подключиться", "Connect"))
                                .font(.body.weight(.semibold))
                            if model.connecting {
                                ProgressView().tint(palette.primaryActionForeground)
                            }
                        }
                        .foregroundStyle(palette.primaryActionForeground)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 46)
                        .background(canConnect ? palette.primaryAction : palette.selection,
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(!canConnect)
                    .opacity(canConnect ? 1 : 0.65)
                }
                .padding(16)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
                .shadow(color: palette.isDark ? .clear : palette.shadow, radius: 6, y: 2)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
            .frame(maxWidth: 460)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(palette.canvas.ignoresSafeArea())
    }

    private func signInField<Field: View>(placeholder: String, @ViewBuilder content: () -> Field) -> some View {
        content()
            .font(.body)
            .foregroundStyle(palette.ink)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .accessibilityLabel(placeholder)
    }
}
