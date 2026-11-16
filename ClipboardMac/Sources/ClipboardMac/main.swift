import AppKit

// LSUIElement=1（Info.plist）+ .accessory：只常驻菜单栏，不占 Dock。
let application = NSApplication.shared
let appDelegate = AppDelegate()
application.delegate = appDelegate
application.setActivationPolicy(.accessory)
application.run()
