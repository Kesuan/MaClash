import AppKit

let arguments = CommandLine.arguments
if arguments.contains("--m1-probe") {
    exit(M1Probe.run())
}
if arguments.contains("--m2-probe") {
    exit(M2Probe.run())
}
if arguments.contains("--m2-system-proxy-smoke") {
    exit(SystemProxySmoke.run())
}
if arguments.contains("--m3-helper-probe") {
    exit(M3Probe.run())
}
if arguments.contains("--m6-tun-probe") {
    exit(M3Probe.runExternalSupervisorProbe())
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let showWindowOnLaunch = arguments.contains("--show-window")
        || ProcessInfo.processInfo.environment["MACLASH_SHOW_WINDOW"] == "1"
    let delegate = AppDelegate(showWindowOnLaunch: showWindowOnLaunch)
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
