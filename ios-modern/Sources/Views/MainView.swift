import SwiftUI

struct MainView: View {
    @EnvironmentObject private var store: AppStore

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

            VStack(spacing: 11) {
                // Top Zone: optional telemetry + Kumone glass status header
                VStack(spacing: 8) {
                    if store.settings.debugModeEnabled && store.settings.showTelemetryStrip {
                        TelemetryStripView()
                    }
                    StatusHeaderView()
                }

                // Reading Zone: clean fixed 2-row recent history card (never clipped)
                if !store.isDraftFocused {
                    HistoryCardView()
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                Spacer(minLength: 0)

                // Thumb Zone: draggable glass pill tab bar + active panel
                if !store.isDraftFocused {
                    VStack(spacing: 10) {
                        ADGlassTabBar(items: tabItems, selection: $store.selectedTab)

                        Group {
                            switch store.selectedTab {
                            case .editing:
                                EditingDeskView()
                            case .symbols:
                                SymbolBoardView()
                            case .phrases:
                                PhraseDeckView()
                            }
                        }
                        .transition(.opacity)
                    }
                } else {
                    // When keyboard is open, keep a slim horizontal symbol shelf directly above the capsule
                    ADHorizontalShelf(spacing: 6, verticalPadding: 2) {
                        ForEach(ADSymbolCatalog.quickShelf(nextSeq: store.nextSequenceNumber)) { item in
                            Button {
                                store.insertSymbol(item)
                            } label: {
                                Text(item.display)
                                    .font(.system(size: 13.5, weight: .semibold, design: item.isSmartSequence ? .monospaced : .default))
                                    .foregroundColor(item.isSmartSequence ? ADTheme.accent : .primary)
                                    .padding(.horizontal, 12)
                                    .frame(height: 32)
                                    .adGlassCapsule(.button, tint: item.isSmartSequence ? ADTheme.accent : nil, shadow: false)
                            }
                            .buttonStyle(.adPressable(scale: 0.92))
                        }
                    }
                }

                // Bottom Floating Voice + Text Capsule (PlayerBar-inspired)
                HoldToTalkBar()
                    .padding(.top, 2)
            }
            .padding(.horizontal, 13)
            .padding(.top, 8)
            .padding(.bottom, 8)
            .animation(ADSpring.pill, value: store.isDraftFocused)

            if let toast = store.toast {
                toastBanner(toast)
                    .padding(.top, 92)
                    .padding(.horizontal, 24)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .zIndex(10)
            }

            if store.isBusyUploading || store.isRecognizingOCR {
                VStack {
                    Spacer()
                    HStack(spacing: 10) {
                        ProgressView()
                            .tint(ADTheme.accent)
                        Text(store.isRecognizingOCR ? "正在离线识字…" : "正在发送图片…")
                            .font(.subheadline)
                            .foregroundColor(.primary)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .adGlassCapsule(.floatingCapsule, shadow: true)
                    .padding(.bottom, 108)
                }
                .zIndex(9)
            }
        }
        .accentColor(ADTheme.accent)
        .animation(ADSpring.quick, value: store.toast?.id)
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
        HStack(spacing: 8) {
            Image(systemName: toastSymbol(for: toast.style))
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(toastColor(for: toast.style))
            Text(toast.text)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(.primary)
                .lineLimit(2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .adGlassCapsule(.floatingCapsule, tint: toastColor(for: toast.style), shadow: true)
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
        case .info: return ADTheme.accent
        case .success: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }
}
