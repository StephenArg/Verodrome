import SwiftUI
import UIKit

/// Centered "loading the next track" badge, shown while a switched-to song (or a seek
/// into a transcoded one) hasn't started yet and the previous song is paused.
///
/// Hosted in its own window so it sits above the full player and sheets. It never takes
/// touches, so skipping again or pausing still works underneath it. Waits a moment
/// before appearing: a cached track starts quicker than that, and flashing a spinner on
/// every skip would be noise.
@MainActor
final class TrackLoadingIndicator {
    static let shared = TrackLoadingIndicator()

    private static let showDelayNanos: UInt64 = 350_000_000

    private var window: PassthroughWindow?
    private var host: UIHostingController<TrackLoadingBadge>?
    private var showTask: Task<Void, Never>?
    private var hideTask: Task<Void, Never>?
    private var isLoading = false

    func setLoading(_ loading: Bool) {
        guard loading != isLoading else { return }
        isLoading = loading
        loading ? scheduleShow() : hide()
    }

    private func scheduleShow() {
        hideTask?.cancel()
        showTask?.cancel()
        showTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.showDelayNanos)
            guard !Task.isCancelled, let self, self.isLoading else { return }
            self.present()
        }
    }

    private func present() {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
        else { return }
        if host == nil {
            let host = UIHostingController(rootView: TrackLoadingBadge(visible: false))
            host.view.backgroundColor = .clear
            let window = PassthroughWindow(windowScene: scene)
            window.windowLevel = .alert
            window.rootViewController = host
            self.host = host
            self.window = window
        }
        window?.isHidden = false
        host?.rootView = TrackLoadingBadge(visible: true)
    }

    private func hide() {
        showTask?.cancel()
        showTask = nil
        guard let window, !window.isHidden else { return }
        host?.rootView = TrackLoadingBadge(visible: false)
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled, let self, !self.isLoading else { return }
            self.window?.isHidden = true
        }
    }
}

private struct TrackLoadingBadge: View {
    let visible: Bool
    @State private var appeared = false

    var body: some View {
        Image(systemName: "waveform")
            .font(.system(size: 34, weight: .semibold))
            .foregroundStyle(.primary)
            .symbolEffect(.variableColor.iterative.dimInactiveLayers, isActive: visible)
            .frame(width: 88, height: 88)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .shadow(color: .black.opacity(0.2), radius: 16, y: 6)
            .scaleEffect(appeared ? 1 : 0.85)
            .opacity(appeared ? 1 : 0)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
            .accessibilityElement()
            .accessibilityLabel("Loading track")
            .onAppear { setAppeared(visible) }
            .onChange(of: visible) { _, newValue in setAppeared(newValue) }
    }

    private func setAppeared(_ value: Bool) {
        withAnimation(.easeOut(duration: 0.18)) { appeared = value }
    }
}
