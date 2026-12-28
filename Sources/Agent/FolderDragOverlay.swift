import AppKit
import QuartzCore

/// A screen-space drag image. The source panel remains the only mouse tracking owner.
final class FolderDragOverlay: NSObject {
    private final class Surface: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }

        init() {
            super.init(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
                       styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
            isOpaque = false
            backgroundColor = .clear
            hasShadow = false
            ignoresMouseEvents = true
            hidesOnDeactivate = false
            isReleasedWhenClosed = false
            animationBehavior = .none
            level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 3)
            collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            setAccessibilityElement(false)
        }
    }

    private let panel = Surface()
    private let iconView = NSImageView()
    private let tag = Surface()
    private let label = NSTextField(labelWithString: "")
    private var center = CGPoint.zero
    private var side: CGFloat = 0
    var isVisible: Bool { panel.isVisible }
    private var liftedSide: CGFloat = 0
    private var slotSide: CGFloat = 0
    private var matchesSlot = false
    private var hint: String?
    private var reduced = false
    private var link: CADisplayLink?
    private var generation = 0
    private var animation: ((CGFloat) -> Void)?
    private var finished: (() -> Void)?
    private var start: CFTimeInterval = 0
    private var duration: CFTimeInterval = 0

    override init() {
        super.init()
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.wantsLayer = true
        iconView.layer?.shadowColor = NSColor.black.cgColor
        iconView.layer?.shadowOpacity = 0.28
        iconView.layer?.shadowRadius = 5
        iconView.layer?.shadowOffset = CGSize(width: 0, height: -3)
        panel.contentView?.addSubview(iconView)

        let glass = NSGlassEffectView()
        glass.cornerRadius = 13
        let content = NSView()
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: content.centerYAnchor)
        ])
        glass.contentView = content
        tag.contentView = glass
    }

    func begin(icon: NSImage, size: CGFloat, center: CGPoint, initialScale: CGFloat = 1) {
        hide()
        reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        iconView.image = icon
        slotSide = size
        matchesSlot = false
        liftedSide = size * (reduced ? 1 : 1.10)
        // Continue from the visible hover size without flashing a resting frame.
        let initial = reduced ? size : size * initialScale
        panel.setContentSize(canvas(for: max(initial, liftedSide)))
        panel.alphaValue = 1
        place(at: center)
        resize(to: initial)
        panel.orderFrontRegardless()
        if !reduced {
            animate(for: 0.12) { [weak self] t in
                guard let self else { return }
                self.resize(to: initial + (self.liftedSide - initial) * t)
            }
        }
    }

    func move(center: CGPoint, hint: String? = nil, matchSlot: Bool = false) {
        guard panel.isVisible, finished == nil else { return }
        place(at: center)
        if matchSlot != matchesSlot && !reduced {
            matchesSlot = matchSlot
            let initial = side
            let target = matchSlot ? slotSide : liftedSide
            animate(for: 0.09) { [weak self] t in
                self?.resize(to: initial + (target - initial) * t)
            }
        }
        if self.hint != hint {
            self.hint = hint
            guard let hint else { tag.orderOut(nil); return }
            label.stringValue = hint
            tag.setContentSize(CGSize(width: ceil(label.fittingSize.width) + 26, height: 26))
        }
        guard hint != nil else { return }
        let size = tag.frame.size
        let bounds = (NSScreen.screens.first { $0.frame.contains(center) } ?? panel.screen)?.frame
            .insetBy(dx: 5, dy: 5) ?? panel.frame
        let offset = liftedSide / 2 + 5
        let y = center.y + offset + size.height <= bounds.maxY
            ? center.y + offset : center.y - offset - size.height
        let x = min(max(center.x - size.width / 2, bounds.minX), bounds.maxX - size.width)
        let origin = CGPoint(x: x.rounded(), y: y.rounded())
        if tag.frame.origin != origin { tag.setFrameOrigin(origin) }
        if !tag.isVisible { tag.orderFrontRegardless() }
    }

    func land(at center: CGPoint, size: CGFloat, completion: @escaping () -> Void) {
        settle(at: center, size: size, removing: false, completion: completion)
    }

    func remove(completion: @escaping () -> Void) {
        settle(at: center, size: side * 0.42, removing: true, completion: completion)
    }

    func hide() {
        cancelAnimation()
        tag.orderOut(nil)
        panel.orderOut(nil)
        hint = nil
        iconView.image = nil
    }

    private func settle(at target: CGPoint, size: CGFloat, removing: Bool,
                        completion: @escaping () -> Void) {
        guard panel.isVisible else { hide(); completion(); return }
        tag.orderOut(nil)
        hint = nil
        let source = center
        let initial = side
        if size > liftedSide {
            panel.setContentSize(canvas(for: size))
            place(at: source)
            resize(to: initial)
        }
        animate(for: reduced ? 0.09 : (removing ? 0.14 : 0.17), completion: { [weak self] in
            self?.hide()
            completion()
        }) { [weak self] t in
            guard let self else { return }
            if self.reduced || removing { self.panel.alphaValue = 1 - t }
            guard !self.reduced else { return }
            self.place(at: CGPoint(x: source.x + (target.x - source.x) * t,
                                   y: source.y + (target.y - source.y) * t))
            self.resize(to: initial + (size - initial) * t)
        }
    }

    private func canvas(for size: CGFloat) -> CGSize {
        let edge = ceil(size) + 28
        return CGSize(width: edge, height: edge)
    }

    private func place(at point: CGPoint) {
        center = point
        let half = panel.frame.width / 2
        let origin = CGPoint(x: (point.x - half).rounded(), y: (point.y - half).rounded())
        if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
    }

    private func resize(to size: CGFloat) {
        side = size
        let inset = (panel.frame.width - size) / 2
        iconView.frame = CGRect(x: inset, y: inset, width: size, height: size)
    }

    // A single clock owns the image size and the landing position. Pointer
    // movement during lift still goes straight to the window, never a spring.
    private func animate(for duration: TimeInterval, completion: (() -> Void)? = nil,
                         update: @escaping (CGFloat) -> Void) {
        cancelAnimation()
        self.duration = duration
        animation = update
        finished = completion
        start = CACurrentMediaTime()
        let display = panel.displayLink(target: self, selector: #selector(step(_:)))
        link = display
        display.add(to: .main, forMode: .common)
        // The display link may pause when a screen goes away mid-drop.
        let token = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.04) { [weak self] in
            guard let self, self.generation == token else { return }
            self.finishAnimation()
        }
    }

    @objc private func step(_ display: CADisplayLink) {
        guard display === link else { return }
        let t = max(0, (display.targetTimestamp - start) / duration)
        if t >= 1 { finishAnimation(); return }
        let remaining = 1 - t
        animation?(1 - remaining * remaining * remaining)
    }

    private func finishAnimation() {
        animation?(1)
        let completion = finished
        cancelAnimation()
        completion?()
    }

    private func cancelAnimation() {
        generation &+= 1
        link?.invalidate()
        link = nil
        animation = nil
        finished = nil
    }
}
