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

                    // Active panel fills ALL remaining vertical space — NO dead empty gap!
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
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                } else {
                    // Keyboard editing mode: collapse middle grid cleanly so keyboard never stalls reflow.
                    Spacer(minLength: 0)

                    ADHorizontalShelf(spacing: 6, verticalPadding: 2) {
                        ForEach(ADSymbolCatalog.quickShelf(nextSeq: store.nextSequenceNumber)) { item in
                            Button {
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
                        }
                    }
                }

                // Real glass #4: Bottom floating Voice + Text capsule (overlay card causes zero layout jump!)
                HoldToTalkBar()
                    .zIndex(5)
            }
            .padding(.horizontal, 13)
            .padding(.top, 8)
            .padding(.bottom, 8)

            if let toast = store.toast {
                toastBanner(toast)
                    .padding(.top, 92)
                    .padding(.horizontal, 24)
                    .transition(.opacity)
                    .allowsHitTesting(false)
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
                    .adKeySurface(cornerRadius: 24)
                    .shadow(color: Color.black.opacity(0.10), radius: 10, y: 3)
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
        .adKeySurface(cornerRadius: 22, tint: toastColor(for: toast.style))
        .shadow(color: Color.black.opacity(0.08), radius: 8, y: 2)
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
