import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private var keyMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // „S” billentyű: sorozat kijelölése. Helyi eseményfigyelővel, hogy szövegmezőben
        // (pl. Beállítások) gépeléskor ne nyelje el a betűt.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
            guard mods.isEmpty, event.charactersIgnoringModifiers?.lowercased() == "s",
                  let win = NSApp.keyWindow, win.attachedSheet == nil, win.sheetParent == nil,
                  !(win.firstResponder is NSText) else { return event }
            self.model.selectBurst()
            return nil
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.shutdown()
    }
}

@main
struct IPhoneFotokApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup("iPhone Fotók") {
            ContentView()
                .environment(delegate.model)
                .frame(minWidth: 960, minHeight: 600)
        }
        .defaultSize(width: 1320, height: 860)
        .commands {
            CommandGroup(replacing: .pasteboard) {
                Button("Kivágás") { NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil) }
                    .keyboardShortcut("x")
                Button("Másolás") { NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil) }
                    .keyboardShortcut("c")
                Button("Beillesztés") { NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil) }
                    .keyboardShortcut("v")
                Divider()
                Button("Összes kijelölése") {
                    if NSApp.keyWindow?.firstResponder is NSText {
                        NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                    } else {
                        delegate.model.selectAllVisible()
                    }
                }
                .keyboardShortcut("a")
                Button("Kijelölés megszüntetése") { delegate.model.clearSelection() }
                    .keyboardShortcut("d")
                Button("Sorozat kijelölése (S)") { delegate.model.selectBurst() }
            }
            CommandGroup(replacing: .newItem) {}
        }
    }
}
