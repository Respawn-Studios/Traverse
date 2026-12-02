import AppKit
import Foundation
import SwiftUI

@MainActor
enum InterfaceFeedback {
    static let briefDelay: Duration = .milliseconds(250)

    static func schedule(at deadline: ContinuousClock.Instant,
                         update: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        Task {
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            if !Task.isCancelled { update() }
        }
    }
}

@MainActor
final class NativeActivityIndicator: NSProgressIndicator {
    private enum State: Equatable { case stopped, immediate, delayed(UUID) }
    private var state = State.stopped
    private var delay: Task<Void, Never>?
    #if DEBUG
    var showsActivityForVerification: Bool { state != .stopped && delay == nil }
    #endif

    func show(_ active: Bool, delayingFor visit: UUID? = nil) {
        let next = active ? visit.map(State.delayed) ?? .immediate : .stopped
        guard next != state else { return }
        state = next
        delay?.cancel(); delay = nil
        switch next {
        case .stopped: stopAnimation(nil)
        case .immediate: startAnimation(nil)
        case .delayed:
            stopAnimation(nil)
            delay = InterfaceFeedback.schedule(at: .now + InterfaceFeedback.briefDelay) { [weak self] in
                guard let self, state == next else { return }
                delay = nil
                startAnimation(nil)
            }
        }
    }

    deinit { delay?.cancel() }
}

/// Keeps neighbouring controls and status text in place as activity settles.
struct ActivityIndicatorSlot: View {
    let visible: Bool
    var label: String? = nil

    var body: some View {
        Color.clear.frame(width: 18, height: 18)
            .overlay {
                if visible {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel(label ?? "").accessibilityHidden(label == nil)
                }
            }
    }
}

/// The action owner keeps its own Stop and status controls available.
struct DelayedActivityIndicator: View {
    let active: Bool
    var label: String? = nil
    @State private var delayElapsed = false

    var body: some View {
        ActivityIndicatorSlot(visible: active && delayElapsed, label: label)
            .task(id: active) {
                delayElapsed = false
                guard active else { return }
                do { try await Task.sleep(for: InterfaceFeedback.briefDelay) }
                catch { return }
                if !Task.isCancelled { delayElapsed = true }
            }
    }
}
