import SwiftUI

struct MainView: View {
    @EnvironmentObject private var store: AppStore
    @State private var selectedTab: Int = 0

    var body: some View {
        ZStack(alignment: .top) {
            Color(UIColor.systemGroupedBackground)
                .ignoresSafeArea()

            VStack(spacing: 12) {
                // Top Zone: telemetry + clean 2-row status header
                VStack(spacing: 8) {
                    if store.settings.debugModeEnabled && store.settings.showTelemetryStrip {
                        TelemetryStripView()
                    }
                    StatusHeaderView()
                }

                // Reading Zone: expands naturally to fill upper screen above the thumb zone
                HistoryCardView()
                    .frame(minHeight: 120)

                // Thumb Control Zone: anchored ergonomically near the bottom
                VStack(spacing: 12) {
                    Picker("模式", selection: $selectedTab) {
                        Text("编辑台").tag(0)
                        Text("短语板").tag(1)
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: selectedTab) { _ in
                        HapticsManager.shared.select()
                    }

                    if selectedTab == 0 {
                        EditingDeskView()
                    } else {
                        PhraseDeckView()
                    }

                    HoldToTalkBar()
                        .padding(.top, 2)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 10)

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
                        Text(store.isRecognizingOCR ? "正在离线识字…" : "正在发送图片…")
                            .font(.subheadline)
                            .foregroundColor(.primary)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                    .clipShape(Capsule())
                    .shadow(color: Color.black.opacity(0.14), radius: 12, y: 4)
                    .padding(.bottom, 118)
                }
                .zIndex(9)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: store.toast?.id)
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
        .padding(.vertical, 10)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .stroke(toastColor(for: toast.style).opacity(0.35), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.12), radius: 10, y: 4)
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
        case .info: return .blue
        case .success: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }
}
