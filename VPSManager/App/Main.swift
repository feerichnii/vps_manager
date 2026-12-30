import AppKit

@main
enum VPSManagerMain {
    static func main() {
        // The tunnel LaunchAgent starts this same binary. It must not open the window or the store.
        if TunnelServiceProcess.runIfRequested() { return }
        VPSManagerApp.main()
    }
}
