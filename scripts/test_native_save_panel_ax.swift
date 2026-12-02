import AppKit
import ApplicationServices

func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success ? value : nil
}

func descendants(_ element: AXUIElement, depth: Int) -> [AXUIElement] {
    guard depth > 0 else { return [element] }
    let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    return [element] + children.flatMap { descendants($0, depth: depth - 1) }
}

let arguments = CommandLine.arguments
let prefix = "io.github.kains2866.epicz.rawpair-test."
let temporaryRoots = ["/private/tmp", "/private/var/folders"].map {
    URL(fileURLWithPath: $0).resolvingSymlinksInPath().path + "/"
}
guard (3...4).contains(arguments.count), let pid = pid_t(arguments[1]), pid == getppid(),
      let target = NSRunningApplication(processIdentifier: pid), let identifier = target.bundleIdentifier,
      identifier.hasPrefix(prefix), UUID(uuidString: String(identifier.dropFirst(prefix.count))) != nil,
      let bundlePath = target.bundleURL?.resolvingSymlinksInPath().path,
      temporaryRoots.contains(where: { bundlePath.hasPrefix($0) }),
      AXIsProcessTrusted() else {
    fputs("NativeSavePanelAX requires an isolated test bundle as its parent and Accessibility access.\n", stderr)
    exit(2)
}
let title = arguments[2]
let alertMessage = arguments.count == 4 ? arguments[3] : nil
let app = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(app, 1)
let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
let sheets = windows.flatMap { descendants($0, depth: 6) }.filter {
    attribute($0, kAXRoleAttribute) as? String == kAXSheetRole
}
for sheet in sheets.reversed() {
    let controls = descendants(sheet, depth: 8)
    if let alertMessage, !controls.contains(where: {
        attribute($0, kAXRoleAttribute) as? String == kAXStaticTextRole
            && attribute($0, kAXValueAttribute) as? String == alertMessage
    }) { continue }
    if let button = controls.first(where: {
        attribute($0, kAXRoleAttribute) as? String == kAXButtonRole
            && attribute($0, kAXTitleAttribute) as? String == title
    }) {
        let result = AXUIElementPerformAction(button, kAXPressAction as CFString)
        exit(result == .success ? 0 : 3)
    }
}
exit(4)
