import AppKit
import LiquidGlassTabBar
import SwiftUI

struct TabBarRepresentable: NSViewRepresentable {
    let items: [LiquidGlassTabItem]
    @Binding var selectedIndex: Int
    var previewDrag: Bool = false

    func makeNSView(context: Context) -> LiquidGlassTabBarView {
        let view = LiquidGlassTabBarView(items: items, initialSelection: selectedIndex) { index, _ in
            selectedIndex = index
        }
        if previewDrag {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                view.setPreviewState(lensCenterX: 158, interactionProgress: 1.0)
            }
        }
        return view
    }

    func updateNSView(_ nsView: LiquidGlassTabBarView, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: LiquidGlassTabBarView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 310, height: proposal.height ?? 50)
    }
}

struct DemoContentView: View {
    @State private var selectedIndex = 2
    let previewDrag = CommandLine.arguments.contains("--preview-drag")

    private let items = [
        LiquidGlassTabItem(id: "contacts", title: "Contacts", symbolName: "person"),
        LiquidGlassTabItem(id: "calls", title: "Calls", symbolName: "phone"),
        LiquidGlassTabItem(id: "chats", title: "Chats", symbolName: "bubble.left.and.bubble.right"),
        LiquidGlassTabItem(id: "settings", title: "Settings", symbolName: "gearshape")
    ]

    var body: some View {
        ZStack(alignment: .bottom) {
            ScrollView {
                VStack(spacing: 10) {
                    ForEach(0..<10, id: \.self) { index in
                        HStack(spacing: 12) {
                            Circle()
                                .fill(Color.primary.opacity(0.08))
                                .frame(width: 42, height: 42)
                            VStack(alignment: .leading, spacing: 6) {
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(Color.primary.opacity(0.14))
                                    .frame(width: 130, height: 12)
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(Color.primary.opacity(0.07))
                                    .frame(width: 210, height: 10)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .background(
                            RoundedRectangle(cornerRadius: 14)
                                .fill(Color.primary.opacity(0.04))
                        )
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 96)
            }

            TabBarRepresentable(items: items, selectedIndex: $selectedIndex, previewDrag: previewDrag)
                .frame(width: 310, height: 50)
                .padding(.bottom, 18)
        }
        .frame(minWidth: 380, minHeight: 580)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

@main
struct LiquidGlassDemoApp: App {
    init() {
        NSApplication.shared.setActivationPolicy(.regular)
        if CommandLine.arguments.contains("--light") {
            NSApplication.shared.appearance = NSAppearance(named: .aqua)
        } else if CommandLine.arguments.contains("--dark") {
            NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    var body: some Scene {
        WindowGroup("Liquid Glass Tab Bar Study") {
            DemoContentView()
        }
        .defaultSize(width: 420, height: 720)
    }
}
