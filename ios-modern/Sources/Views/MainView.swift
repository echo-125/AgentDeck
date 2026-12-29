import SwiftUI

struct MainView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.colorScheme) private var colorScheme

    private let tabItems: [ADGlassTabBar<ADMainTab>.Item] = [
        .init(tab: .editing, title: "编辑台", icon: "slider.horizontal.3"),
        .init(tab: .symbols, title: "符号板", icon: "number"),
        .init(tab: .phrases, title: "短语板", icon: "square.grid.2x2"),
    ]

    var body: some View {
        ZStack(alignment: .top) {
            ADAmbientBackground(
                isRecording: store.isRecordingActive,
                isCancelArmed: store.recordingPhase == .cancelArmed
            )

            VStack(spacing: 10) {
                // Top Zone: optional telemetry + real glass #1 (StatusHeaderView)
                VStack(spacing: 8) {
                    if store.settings.debugModeEnabled && store.settings.showTelemetryStrip {
                        TelemetryStripView()
                    }
                    StatusHeaderView()
                }

                if !store.isDraftFocused {
                    // Real glass #2: compact 2-row recent history card
                    HistoryCardView()

                    // Real glass #3: draggable pill tab bar (only intercepts touches inside its frame)
                    ADGlassTabBar(items: tabItems, selection: $store.selectedTab)

                    // Keep all 3 lightweight panels mounted inside a persistent ZStack so
                    // switching tabs NEVER destroys/recreates UIScrollView mid-gesture,
                    // preserves scroll offset, and switches instantaneously.
                    ZStack(alignment: .top) {
                        EditingDeskView()
                            .opacity(store.selectedTab == .editing ? 1 : 0)
                            .allowsHitTesting(store.selectedTab == .editing)
                            .accessibilityHidden(store.selectedTab != .editing)

                        SymbolBoardView()
                            .opacity(store.selectedTab == .symbols ? 1 : 0)
                            .allowsHitTesting(store.selectedTab == .symbols)
                            .accessibilityHidden(store.selectedTab != .symbols)

                        PhraseDeckView()
                            .opacity(store.selectedTab == .phrases ? 1 : 0)
                            .allowsHitTesting(store.selectedTab == .phrases)
                            .accessibilityHidden(store.selectedTab != .phrases)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                } else {
                    // Keyboard editing mode: collapse middle grid cleanly so keyboard never stalls reflow.
                    Spacer(minLength: 0)

                    ADHorizontalShelf(spacing: 6, verticalPadding: 2) {
                        ForEach(ADSymbolCatalog.quickShelf(nextSeq: store.nextSequenceNumber)) { item in
                            let chip = Button {
                                store.insertSymbol(item)
                            } label: {
                                Text(item.display)
                                    .font(.system(size: 13.5, weight: .semibold, design: item.isSmartSequence ? .monospaced : .default))
                                    .foregroundColor(item.isSmartSequence ? ADTheme.accent : .primary)
                                    .padding(.horizontal, 12)
                                    .frame(height: 34)
                                    .adChipSurface(tint: item.isSmartSequence ? ADTheme.accent : nil)
                            }
                            .buttonStyle(.adPressable(scale: 0.92))

                            if item.isSmartSequence {
                                chip.contextMenu {
                                    Button {
                                        store.resetSmartSequence()
                                    } label: {
                                        Label("重置序号为 1.", systemImage: "arrow.counterclockwise")
                                    }
                                }
                            } else {
                                chip
                            }
                        }
                    }
                }

                // Real glass #4: Bottom floating Voice + Text capsule (overlay card causes zero layout jump)
                HoldToTalkBar()
                    .zIndex(5)
            }
            .padding(.horizontal, 13)
            .padding(.top, 8)
            .padding(.bottom, 8)

            // High-contrast Dynamic-Island-style floating Toast anchored cleanly at top safe area.
            // Never blocks taps/scrolls and never obscures host controls inside StatusHeaderView.
            if let toast = store.toast {
                toastBanner(toast)
                    .padding(.top, 2)
                    .padding(.horizontal, 20)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .allowsHitTesting(false)
                    .zIndex(20)
            }

            if store.isBusyUploading || store.isRecognizingOCR {
                VStack {
                    Spacer()
                    HStack(spacing: 10) {
                        ProgressView()
                            .tint(.white)
                        Text(store.isRecognizingOCR ? "正在离线识字…" : "正在发送图片…")
                            .font(.subheadline)
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 11)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color(red: 0.12, green: 0.13, blue: 0.15).opacity(0.92))
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.6)
                    )
                    .shadow(color: Color.black.opacity(0.20), radius: 12, y: 4)
                    .padding(.bottom, 108)
                }
                .allowsHitTesting(false)
                .zIndex(15)
            }
        }
        .accentColor(ADTheme.accent)
        .animation(ADSpring.snappy, value: store.toast?.id)
        .onAppear {
            CrashRecorder.recordBootStage("mainview_appear")
            DispatchQueue.main.async {
                store.bootstrapAfterFirstFrame()
            }
        }
        .sheet(isPresented: $store.showSettingsSheet) {
            SettingsView()
        }
        .sheet(isPresented: $store.showHistorySheet) {
            HistorySheetView()
        }
        .sheet(isPresented: $store.showOCRPreview) {
            OCRPreviewSheet(text: $store.ocrPreviewText) { text, enter in
                store.sendText(text, enter: enter)
            } onCopy: { text in
                store.copyToClipboard(text, label: "已复制识字结果")
            }
        }
        .sheet(isPresented: $store.showDebugConsoleSheet) {
            DebugConsoleView(embedInNavigation: true)
        }
        .sheet(isPresented: $store.showProtocolProbeSheet) {
            NavigationView {
                ProtocolProbeView()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") {
                                store.showProtocolProbeSheet = false
                            }
                        }
                    }
            }
            .navigationViewStyle(.stack)
            .accentColor(ADTheme.accent)
        }
        .sheet(item: $store.activePickerSource) { source in
            switch source {
            case .camera(let purpose):
                CameraImagePicker { image in
                    store.handlePickedImage(image, for: purpose)
                }
            case .photoLibrary(let purpose):
                PhotoLibraryPicker { image in
                    store.handlePickedImage(image, for: purpose)
                }
            }
        }
        .confirmationDialog(
            dialogTitle,
            isPresented: Binding(
                get: { store.showMediaSourceDialog != nil },
                set: { if !$0 { store.showMediaSourceDialog = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let purpose = store.showMediaSourceDialog {
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button("拍照") {
                        store.activePickerSource = .camera(purpose)
                    }
                }
                Button("从相册选择") {
                    store.activePickerSource = .photoLibrary(purpose)
                }
                Button("取消", role: .cancel) {}
            }
        }
        .confirmationDialog(
            "切换电脑或重连",
            isPresented: $store.showHostSwitcherSheet,
            titleVisibility: .visible
        ) {
            ForEach(store.hosts) { host in
                Button(host.id == store.activeHostId ? "✓ \(host.displayName) (\(host.trimmedHost))" : "\(host.displayName) (\(host.trimmedHost))") {
                    store.selectHost(host)
                }
            }
            Button("重新连接当前主机") {
                store.manualReconnect()
            }
            Button("取消", role: .cancel) {}
        }
    }

    private var dialogTitle: String {
        switch store.showMediaSourceDialog {
        case .sendImage: return "发送图片到电脑"
        case .ocr: return "选择要识字的图片"
        case .none: return ""
        }
    }

    private func toastBanner(_ toast: ToastMessage) -> some View {
        let isDark = (colorScheme == .dark)
        let bgColor = isDark
            ? Color(red: 0.19, green: 0.20, blue: 0.23).opacity(0.95)
            : Color(red: 0.11, green: 0.12, blue: 0.14).opacity(0.93)

        return HStack(spacing: 7) {
            Image(systemName: toastSymbol(for: toast.style))
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(toastColor(for: toast.style))
            Text(toast.text)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundColor(.white)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8.5)
        .background(Capsule(style: .continuous).fill(bgColor))
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(
                    isDark ? Color.white.opacity(0.18) : Color.white.opacity(0.10),
                    lineWidth: 0.6
                )
        )
        .shadow(color: Color.black.opacity(isDark ? 0.42 : 0.20), radius: 14, y: 5)
    }

    private func toastSymbol(for style: ToastMessage.Style) -> String {
        switch style {
        case .info: return "info.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    private func toastColor(for style: ToastMessage.Style) -> Color {
        switch style {
        case .info: return Color(red: 0.98, green: 0.42, blue: 0.42)
        case .success: return Color(red: 0.28, green: 0.85, blue: 0.46)
        case .warning: return Color(red: 1.0, green: 0.72, blue: 0.22)
        case .error: return Color(red: 1.0, green: 0.36, blue: 0.34)
        }
    }
}
