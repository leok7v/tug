import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {

    // Single-window app: closing the window quits.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    // Power the guest off before we exit. Defer termination, run the (blocking)
    // shutdown off the main thread, then let the app quit.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        var reply = NSApplication.TerminateReply.terminateNow
        if let engine = Guest.current {
            DispatchQueue.global(qos: .userInitiated).async {
                engine.shutdown()
                DispatchQueue.main.async { NSApp.reply(toApplicationShouldTerminate: true) }
            }
            reply = .terminateLater
        }
        return reply
    }
}

@main
struct BoatApp: SwiftUI.App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var console = Console()

    var body: some Scene {
        Window("TugBoat", id: "boat") { RootView(console: console) }
        Settings { BoatSettingsView() }
    }
}

struct BoatSettingsView: View {

    @AppStorage("guestArch") private var guestArch = GuestArch.defaultForPlatform.rawValue

    var body: some View {
        Form {
            Picker("Guest architecture", selection: $guestArch) {
                ForEach(GuestArch.allCases, id: \.rawValue) { arch in Text(arch.rawValue).tag(arch.rawValue) }
            }
            .pickerStyle(.radioGroup)
            Text("RISC-V runs the TinyEMU interpreter (portable, the iOS/Android "
               + "engine). ARM64 runs a hardware-virtualized Linux via Apple "
               + "Virtualization (≈12× faster — macOS only). Switching restarts "
               + "the guest.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(width: 420)
    }

}
