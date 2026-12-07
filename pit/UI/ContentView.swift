import SwiftUI

/// Root of the main window: sidebar + top bar + card grid.
struct ContentView: View {
    @Environment(LibraryModel.self) private var model
    @Environment(SettingsModel.self) private var settings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Cancellable auto-dismiss for the unsupported-paste toast.
    @State private var toastDismissTask: Task<Void, Never>?

    var body: some View {
        @Bindable var model = model
        @Bindable var settings = settings

        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(
                    min: Theme.Layout.sidebarMinWidth,
                    ideal: Theme.Layout.sidebarIdealWidth,
                    max: Theme.Layout.sidebarMaxWidth)
        } detail: {
            VStack(spacing: 0) {
                TopBarView()
                    .padding(.horizontal, Theme.Layout.contentMargin)
                    .padding(.vertical, 12)
                Divider()
                ItemGridView()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .sheet(item: $model.textDetailItem) { item in
            TextDetailSheet(item: item)
        }
        .sheet(item: $model.tagEditorItem) { item in
            TagEditorSheet(item: item)
        }
        .sheet(isPresented: $model.showingCollectionEditor) {
            CollectionEditorSheet()
        }
        .sheet(isPresented: $settings.showingSettings) {
            SettingsView()
        }
        .overlay(alignment: .bottom) {
            if let message = model.unsupportedMessage {
                UnsupportedToast(message: message)
                    .transition(reduceMotion
                        ? .opacity
                        : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(Motion.uiSpring, value: model.unsupportedMessage)
        // Cancel-and-restart auto-dismiss so back-to-back toasts don't
        // let an old timer swallow the new one.
        .onChange(of: model.unsupportedMessage) { _, message in
            toastDismissTask?.cancel()
            guard message != nil else { return }
            toastDismissTask = Task {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                model.unsupportedMessage = nil
            }
        }
        .background(Theme.Colors.bg)
    }
}

private struct UnsupportedToast: View {
    let message: String

    var body: some View {
        Text(message)
            .font(Theme.Fonts.body)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: .capsule)
            .overlay(Capsule().strokeBorder(Theme.Colors.strokeHover))
            .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
            .padding(.bottom, 20)
    }
}
