import AppKit
import QuartzCore
import SwiftUI

@MainActor
final class NativeToolPageViewport: NSView {
    var finishPageTransition: (() -> Void)?
    var isAnimatingPage = false

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { finishPageTransition?() }
        super.viewWillMove(toWindow: newWindow)
    }
}

struct NativeToolPageHost<ID: Hashable>: NSViewControllerRepresentable {
    let page: ID
    // Capture identity-specific display values when building content. An
    // outgoing tree observing the new selection would replace its facts before
    // the fade finishes. Commands can keep their live, revalidating owner.
    let content: AnyView
    let motion: BrowserMotionPreferences

    func makeNSViewController(context: Context) -> Controller { Controller() }
    func updateNSViewController(_ controller: Controller, context: Context) {
        controller.show(page, content: content, motion: motion)
    }
    static func dismantleNSViewController(_ controller: Controller, coordinator: ()) {
        controller.finishTransition()
    }

    @MainActor final class Controller: NSViewController {
        private static var formFade: String { "traverse-tool-form-fade" }
        private final class PageContainer: NSView {
            var acceptsInput = true
            override func hitTest(_ point: NSPoint) -> NSView? {
                guard acceptsInput, (layer?.presentation()?.opacity ?? Float(alphaValue)) > 0.05 else { return nil }
                return super.hitTest(point)
            }
        }
        private struct Entry {
            let page: ID
            let host: InterfaceHostingController<AnyView>
            let container: PageContainer
        }
        private struct Transition {
            let id: UUID
            let outgoing: Entry
            let incoming: Entry
        }
        private var current: Entry?
        private var transition: Transition?

        override func loadView() {
            let root = NativeToolPageViewport()
            root.finishPageTransition = { [weak self] in self?.finishTransition() }
            root.wantsLayer = true
            // NSView no longer clips by default on macOS14+. A native form
            // must stay within its fixed viewport while its layout settles.
            root.clipsToBounds = true; root.layer?.masksToBounds = true
            root.identifier = .init("tool-page-viewport")
            view = root
            ToolContentMotion.registerPageViewport(root)
        }
        func show(_ page: ID, content: AnyView, motion: BrowserMotionPreferences) {
            loadViewIfNeeded()
            let duration = ToolPageMotionPolicy.crossfadeDuration(motion)
            if let transition, transition.incoming.page == page {
                transition.incoming.host.content = content
                if duration == 0 { finishTransition() }
                return
            }
            // An explicit newer click takes precedence. End only this owner's
            // current transition; stale completion cannot remove a newer page.
            finishTransition()
            if let current, current.page == page {
                current.host.content = content
                return
            }
            if let editor = view.window?.firstResponder as? NSTextView, editor.isFieldEditor,
               let container = current?.container, editor.isDescendant(of: container) {
                _ = view.window?.makeFirstResponder(nil)
            }
            let host = InterfaceHostingController(rootView: content)
            host.sizingOptions = []
            addChild(host)
            let container = PageContainer(frame: view.bounds)
            container.autoresizingMask = [.width, .height]
            container.wantsLayer = true
            container.clipsToBounds = true; container.layer?.masksToBounds = true
            container.identifier = .init("tool-page-live-container")
            host.view.clipsToBounds = true; host.view.layer?.masksToBounds = true
            host.view.identifier = .init("tool-page-form")
            host.view.frame = container.bounds; host.view.autoresizingMask = [.width, .height]
            container.addSubview(host.view)
            let incoming = Entry(page: page, host: host, container: container)
            view.addSubview(container)
            guard let outgoing = current else { current = incoming; return }
            guard duration > 0, view.window?.isVisible == true else {
                remove(outgoing); current = incoming; return
            }
            outgoing.container.acceptsInput = false
            outgoing.container.setAccessibilityHidden(true)
            view.layoutSubtreeIfNeeded()
            let id = UUID()
            transition = .init(id: id, outgoing: outgoing, incoming: incoming)
            (view as? NativeToolPageViewport)?.isAnimatingPage = true
            // Both forms are laid out before the compositor starts. Their
            // opacity intervals touch at zero, so glyphs never overlap.
            let start = CACurrentMediaTime()
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                Task { @MainActor [weak self] in
                    guard self?.transition?.id == id else { return }
                    self?.finishTransition()
                }
            }
            fadeForm(outgoing.container, values: [1, 0, 0], duration: duration, start: start)
            fadeForm(container, values: [0, 0, 1], duration: duration, start: start)
            CATransaction.commit()
        }
        private func fadeForm(_ container: PageContainer, values: [Double], duration: TimeInterval, start: CFTimeInterval) {
            guard let layer = container.layer else { return }
            let animation = CAKeyframeAnimation(keyPath: "opacity")
            animation.values = values
            animation.keyTimes = [0, 0.34, 1]
            animation.timingFunctions = [CAMediaTimingFunction(name: .easeIn), CAMediaTimingFunction(name: .easeOut)]
            animation.beginTime = layer.convertTime(start, from: nil)
            animation.duration = duration
            animation.fillMode = .both
            animation.isRemovedOnCompletion = false
            layer.add(animation, forKey: Self.formFade)
        }
        func finishTransition() {
            guard let transition else { return }
            self.transition = nil
            (view as? NativeToolPageViewport)?.isAnimatingPage = false
            remove(transition.outgoing)
            transition.incoming.container.layer?.removeAnimation(forKey: Self.formFade)
            current = transition.incoming
        }
        private func remove(_ entry: Entry) {
            entry.container.layer?.removeAnimation(forKey: Self.formFade)
            entry.container.removeFromSuperview()
            entry.host.removeFromParent()
        }
    }
}
