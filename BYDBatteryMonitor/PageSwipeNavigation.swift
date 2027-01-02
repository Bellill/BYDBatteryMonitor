import SwiftUI
import UIKit
import Combine

// MARK: - 1. 弹性滑块圆角胶囊分段栏
struct CapsuleSegmentItem: Identifiable, Equatable {
    let id: Int
    let title: String
    var badgeCount: Int? = nil
    var statusDotColor: Color? = nil
}

struct AnimatedCapsuleSegmentBar: View {
    @Binding var selection: Int
    let items: [CapsuleSegmentItem]
    @Namespace private var pillNamespace

    var body: some View {
        HStack(spacing: 4) {
            ForEach(items) { item in
                let isSelected = (selection == item.id)
                Button {
                    guard selection != item.id else { return }
                    UISelectionFeedbackGenerator().selectionChanged()
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        selection = item.id
                    }
                } label: {
                    HStack(spacing: 5) {
                        if let dotColor = item.statusDotColor {
                            Circle()
                                .fill(dotColor)
                                .frame(width: 6, height: 6)
                        }
                        Text(item.title)
                            .font(.system(size: 13, weight: isSelected ? .bold : .medium, design: .rounded))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)

                        if let count = item.badgeCount, count > 0 {
                            Text("\(count)")
                                .font(.system(size: 10, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1.5)
                                .background(
                                    (isSelected ? ConsumerTheme.emeraldStart : Color.primary).opacity(0.12),
                                    in: Capsule()
                                )
                        }
                    }
                    .foregroundStyle(isSelected ? ConsumerTheme.emeraldStart : .secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .padding(.horizontal, 6)
                    .background {
                        if isSelected {
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .fill(Color(.secondarySystemGroupedBackground))
                                .shadow(color: Color.black.opacity(0.07), radius: 4, x: 0, y: 2)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                                        .stroke(ConsumerTheme.emeraldStart.opacity(0.25), lineWidth: 0.9)
                                )
                                .matchedGeometryEffect(id: "ActiveCapsulePill", in: pillNamespace)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: selection)
    }
}

// MARK: - 2. 跨主 Tab 与子分段串联滑动协调器
@MainActor
final class PageSwipeCoordinator: ObservableObject {
    @Published var dragOffset: CGFloat = 0
    @Published var transitionOffset: CGFloat = 0
    @Published var transitionOpacity: Double = 1.0
    @Published var isListEditing: Bool = false

    static func nextDestination(
        forward: Bool,
        tab: Int,
        healthSub: Int,
        rideSub: Int
    ) -> (tab: Int, healthSub: Int, rideSub: Int)? {
        if forward {
            switch tab {
            case 0:
                return (1, 0, rideSub)
            case 1:
                if healthSub < 2 { return (1, healthSub + 1, rideSub) }
                return (2, healthSub, 0)
            case 2:
                if rideSub < 1 { return (2, healthSub, rideSub + 1) }
                return (3, healthSub, rideSub)
            default:
                return nil
            }
        } else {
            switch tab {
            case 3:
                return (2, healthSub, 1)
            case 2:
                if rideSub > 0 { return (2, healthSub, rideSub - 1) }
                return (1, 2, rideSub)
            case 1:
                if healthSub > 0 { return (1, healthSub - 1, rideSub) }
                return (0, healthSub, rideSub)
            default:
                return nil
            }
        }
    }
}

struct PageSwipeMotionModifier: ViewModifier {
    @ObservedObject var coordinator: PageSwipeCoordinator

    func body(content: Content) -> some View {
        content
            .offset(x: coordinator.dragOffset + coordinator.transitionOffset)
            .opacity(coordinator.transitionOpacity)
    }
}

extension View {
    func pageSwipeMotion(_ coordinator: PageSwipeCoordinator) -> some View {
        modifier(PageSwipeMotionModifier(coordinator: coordinator))
    }
}

// MARK: - 3. UIKit 窗口级方向锁定与防冲突手势桥接
struct GlobalPageSwipeInstaller: UIViewRepresentable {
    @Binding var selectedTab: Int
    @Binding var healthSubTab: Int
    @Binding var rideSubTab: Int
    @ObservedObject var coordinator: PageSwipeCoordinator

    func makeCoordinator() -> GestureCoordinator {
        GestureCoordinator(parent: self)
    }

    func makeUIView(context: Context) -> SwipeWindowAttachmentView {
        let view = SwipeWindowAttachmentView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.gestureCoordinator = context.coordinator
        return view
    }

    func updateUIView(_ uiView: SwipeWindowAttachmentView, context: Context) {
        context.coordinator.parent = self
        uiView.gestureCoordinator = context.coordinator
        uiView.attachIfNeeded()
    }

    static func dismantleUIView(_ uiView: SwipeWindowAttachmentView, coordinator: GestureCoordinator) {
        uiView.detachRecognizer()
    }
}

final class SwipeWindowAttachmentView: UIView {
    weak var gestureCoordinator: GestureCoordinator?
    private weak var attachedWindow: UIWindow?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        attachIfNeeded()
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        if newWindow == nil {
            detachRecognizer()
        }
        super.willMove(toWindow: newWindow)
    }

    func attachIfNeeded() {
        guard let win = window, let coord = gestureCoordinator else { return }
        if attachedWindow !== win {
            detachRecognizer()
            win.addGestureRecognizer(coord.panRecognizer)
            attachedWindow = win
        }
    }

    func detachRecognizer() {
        if let coord = gestureCoordinator, let win = attachedWindow {
            win.removeGestureRecognizer(coord.panRecognizer)
        }
        attachedWindow = nil
    }
}

@MainActor
final class GestureCoordinator: NSObject, UIGestureRecognizerDelegate {
    var parent: GlobalPageSwipeInstaller

    lazy var panRecognizer: UIPanGestureRecognizer = {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.delegate = self
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = true
        return pan
    }()

    init(parent: GlobalPageSwipeInstaller) {
        self.parent = parent
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if parent.coordinator.isListEditing { return false }
        guard let win = (gestureRecognizer.view as? UIWindow) ?? touch.window else { return false }

        let loc = touch.location(in: win)
        if loc.x < 24 || loc.x > win.bounds.width - 16 { return false }

        if let rootVC = win.rootViewController {
            if rootVC.presentedViewController != nil { return false }
            if Self.isActiveTabShowingPushedDetail(rootVC) { return false }
        }

        var cur: UIView? = touch.view
        while let v = cur {
            if v is UITabBar || v is UISlider || v is UISwitch || v is UISegmentedControl
                || v is UITextField || v is UITextView || v is UIStepper {
                return false
            }
            if let sv = v as? UIScrollView, sv.isDecelerating {
                return false
            }
            let cls = NSStringFromClass(type(of: v))
            if cls.contains("MKMap") || cls.contains("VKMap") || cls.contains("MapCanvas")
                || cls.contains("MapKit") || cls.contains("ContextMenu") || cls.contains("Popover") {
                return false
            }
            cur = v.superview
        }
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
        let vel = pan.velocity(in: pan.view)
        return abs(vel.x) > abs(vel.y) * 1.35 && abs(vel.x) > 35
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === panRecognizer else { return false }
        if let sv = otherGestureRecognizer.view as? UIScrollView {
            let cls = NSStringFromClass(type(of: sv))
            if cls.contains("MKMap") || cls.contains("VKMap") { return false }
            let canScrollHorizontally = sv.contentSize.width > sv.bounds.width + 2 && sv.bounds.width > 0
            return !canScrollHorizontally
        }
        let otherCls = NSStringFromClass(type(of: otherGestureRecognizer))
        if otherCls.contains("SwipeAction") && !parent.coordinator.isListEditing {
            return true
        }
        return false
    }

    @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
        let dx = pan.translation(in: pan.view).x
        let vx = pan.velocity(in: pan.view).x
        let curTab = parent.selectedTab
        let curHealth = parent.healthSubTab
        let curRide = parent.rideSubTab

        switch pan.state {
        case .began, .changed:
            let forward = dx < 0
            let canMove = PageSwipeCoordinator.nextDestination(
                forward: forward, tab: curTab, healthSub: curHealth, rideSub: curRide
            ) != nil
            parent.coordinator.dragOffset = canMove
                ? max(-105, min(105, dx * 0.40))
                : max(-26, min(26, dx * 0.14))

        case .ended:
            let forward = dx < 0
            let dest = PageSwipeCoordinator.nextDestination(
                forward: forward, tab: curTab, healthSub: curHealth, rideSub: curRide
            )
            let velocityAligned = forward ? (vx <= 140) : (vx >= -140)
            let byDistance = abs(dx) > 54 && velocityAligned
            let byFlick = abs(vx) > 350 && abs(dx) > 16 && ((dx < 0 && vx < 0) || (dx > 0 && vx > 0))

            if let dest = dest, (byDistance || byFlick) {
                UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.75)
                parent.coordinator.dragOffset = 0
                parent.coordinator.transitionOffset = forward ? 44 : -44
                parent.coordinator.transitionOpacity = 0.84

                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                    if parent.healthSubTab != dest.healthSub { parent.healthSubTab = dest.healthSub }
                    if parent.rideSubTab != dest.rideSub { parent.rideSubTab = dest.rideSub }
                }
                if parent.selectedTab != dest.tab {
                    parent.selectedTab = dest.tab
                }
                withAnimation(.spring(response: 0.26, dampingFraction: 0.88)) {
                    parent.coordinator.transitionOffset = 0
                    parent.coordinator.transitionOpacity = 1.0
                }
            } else {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.84)) {
                    parent.coordinator.dragOffset = 0
                }
            }

        default:
            withAnimation(.spring(response: 0.25, dampingFraction: 0.84)) {
                parent.coordinator.dragOffset = 0
            }
        }
    }

    private static func isActiveTabShowingPushedDetail(_ vc: UIViewController?) -> Bool {
        guard let vc = vc else { return false }
        if let nav = vc as? UINavigationController {
            if nav.viewControllers.count > 1 { return true }
            return isActiveTabShowingPushedDetail(nav.topViewController)
        }
        if let tab = vc as? UITabBarController {
            return isActiveTabShowingPushedDetail(tab.selectedViewController)
        }
        for child in vc.children where child.viewIfLoaded?.window != nil {
            if isActiveTabShowingPushedDetail(child) { return true }
        }
        return false
    }
}
