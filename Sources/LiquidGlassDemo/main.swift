import AppKit
import LiquidGlassTabBar
import SwiftUI

struct TabBarRepresentable: NSViewRepresentable {
    let items: [LiquidGlassTabItem]
    @Binding var selectedIndex: Int

    func makeNSView(context: Context) -> LiquidGlassTabBarView {
        LiquidGlassTabBarView(items: items, initialSelection: selectedIndex) { index, _ in
            selectedIndex = index
        }
    }

    func updateNSView(_ nsView: LiquidGlassTabBarView, context: Context) {}
}

struct DemoContentView: View {
    @State private var selectedIndex = 2

    private let items = [
        LiquidGlassTabItem(id: "contacts", title: "Contacts", symbolName: "person.circle"),
        LiquidGlassTabItem(id: "calls", title: "Calls", symbolName: "phone"),
        LiquidGlassTabItem(id: "chats", title: "Chats", symbolName: "bubble.left.and.bubble.right.fill"),
        LiquidGlassTabItem(id: "settings", title: "Settings", symbolName: "gearshape")
    ]

    var body: some View {
        ZStack(alignment: .bottom) {
            ScrollView {
                VStack(spacing: 14) {
                    ForEach(0..<12, id: \.self) { index in
                        RoundedRectangle(cornerRadius: 16)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color(hue: Double(index) / 12.0, saturation: 0.55, brightness: 0.35),
                                        Color(hue: Double((index + 3) % 12) / 12.0, saturation: 0.45, brightness: 0.20)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(height: 110)
                            .overlay(alignment: .leading) {
                                Text("Tab: \(items[selectedIndex].title) — Row \(index + 1)")
                                    .font(.headline)
                                    .foregroundStyle(.white.opacity(0.9))
                                    .padding()
                            }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 96)
            }

            TabBarRepresentable(items: items, selectedIndex: $selectedIndex)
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
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    var body: some Scene {
        WindowGroup("Liquid Glass Tab Bar Study") {
            DemoContentView()
        }
        .defaultSize(width: 420, height: 720)
    }
}
