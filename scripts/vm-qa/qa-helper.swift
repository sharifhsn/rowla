// Guest-side helper for the VM QA run. It only runs inside the disposable VM.
//
//   qa-helper backdrop                  striped window just above the wallpaper
//   qa-helper click X Y                 left click at global point (top-left origin)
//   qa-helper scroll X Y LINES          move there, then scroll; negative LINES scrolls down
//   qa-helper front                     bundle id of the frontmost app
//   qa-helper bar PID                   Rowla's bar windows and buttons as JSON
//   qa-helper barframe PID              first bar window as "x y width height" (points)
//   qa-helper find PID TEXT             center of the first button whose title or label has TEXT
//   qa-helper scale PNG                 image pixels per screen point
//   qa-helper crop PNG X Y W H OUT      write that pixel region of PNG to OUT
//   qa-helper sample PNG X Y W H        mean and spread of an image region as JSON
import AppKit
import ApplicationServices

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(1)
}

func number(_ index: Int) -> Double {
    guard CommandLine.arguments.count > index, let value = Double(CommandLine.arguments[index]) else {
        fail("missing number argument \(index)")
    }
    return value
}

func backdrop() -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    guard let screen = NSScreen.main else { fail("no screen") }
    let window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
    window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
    window.ignoresMouseEvents = true
    let stripes = NSImage(size: NSSize(width: 40, height: 40), flipped: false) { rect in
        NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1).setFill()
        rect.fill()
        NSColor(srgbRed: 0, green: 0.8, blue: 0, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: 20, height: 40).fill()
        return true
    }
    window.backgroundColor = NSColor(patternImage: stripes)
    window.orderFrontRegardless()
    app.run()
    exit(0)
}

func post(_ event: CGEvent?) {
    guard let event else { fail("could not create event") }
    event.post(tap: .cghidEventTap)
    usleep(40_000)
}

func click(_ x: Double, _ y: Double) {
    let point = CGPoint(x: x, y: y)
    post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left))
    post(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left))
    post(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left))
}

func scroll(_ x: Double, _ y: Double, _ lines: Int32) {
    let point = CGPoint(x: x, y: y)
    post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left))
    let step: Int32 = lines < 0 ? -1 : 1
    for _ in 0..<abs(lines) {
        post(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: step, wheel2: 0, wheel3: 0))
    }
}

func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
    var value: AnyObject?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

func frame(_ element: AXUIElement) -> [Double] {
    var point = CGPoint.zero
    var size = CGSize.zero
    if let value = attribute(element, kAXPositionAttribute) { AXValueGetValue(value as! AXValue, .cgPoint, &point) }
    if let value = attribute(element, kAXSizeAttribute) { AXValueGetValue(value as! AXValue, .cgSize, &size) }
    return [point.x, point.y, size.width, size.height]
}

func buttons(_ element: AXUIElement, into list: inout [[String: Any]]) {
    if (attribute(element, kAXRoleAttribute) as? String) == kAXButtonRole {
        list.append([
            "title": attribute(element, kAXTitleAttribute) as? String ?? "",
            "label": attribute(element, kAXDescriptionAttribute) as? String ?? "",
            "frame": frame(element),
        ])
    }
    for child in attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
        buttons(child, into: &list)
    }
}

func bar(_ pid: pid_t) {
    guard AXIsProcessTrusted() else { fail("helper is not trusted for Accessibility") }
    var windows: [[String: Any]] = []
    for window in attribute(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement] ?? [] {
        var list: [[String: Any]] = []
        buttons(window, into: &list)
        windows.append(["frame": frame(window), "buttons": list])
    }
    print(String(data: try! JSONSerialization.data(withJSONObject: ["windows": windows]), encoding: .utf8)!)
}

func barWindows(_ pid: pid_t) -> [AXUIElement] {
    guard AXIsProcessTrusted() else { fail("helper is not trusted for Accessibility") }
    return attribute(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement] ?? []
}

func barFrame(_ pid: pid_t) {
    guard let window = barWindows(pid).first else { fail("no bar window") }
    print(frame(window).map { String(Int($0.rounded())) }.joined(separator: " "))
}

func find(_ pid: pid_t, _ text: String) {
    for window in barWindows(pid) {
        var list: [[String: Any]] = []
        buttons(window, into: &list)
        for button in list {
            let words = ((button["title"] as! String) + " " + (button["label"] as! String)).lowercased()
            if words.contains(text.lowercased()), let f = button["frame"] as? [Double] {
                print(Int(f[0] + f[2] / 2), Int(f[1] + f[3] / 2))
                return
            }
        }
    }
    fail("no button with \(text)")
}

func scale(_ path: String) {
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
          let screen = NSScreen.main else { fail("cannot read \(path)") }
    print(Int((Double(image.width) / screen.frame.width).rounded()))
}

func crop(_ path: String, _ x: Int, _ y: Int, _ w: Int, _ h: Int, _ output: String) {
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
          let region = image.cropping(to: CGRect(x: x, y: y, width: w, height: h)),
          let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: output) as CFURL, "public.png" as CFString, 1, nil)
    else { fail("cannot crop \(path)") }
    CGImageDestinationAddImage(destination, region, nil)
    guard CGImageDestinationFinalize(destination) else { fail("cannot write \(output)") }
}

func sample(_ path: String, _ x: Int, _ y: Int, _ w: Int, _ h: Int) {
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
          let crop = image.cropping(to: CGRect(x: x, y: y, width: w, height: h)) else { fail("cannot read \(path)") }
    let width = crop.width, height = crop.height
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
    var sum = [0.0, 0.0, 0.0], squares = [0.0, 0.0, 0.0]
    for i in stride(from: 0, to: pixels.count, by: 4) {
        for c in 0..<3 {
            let v = Double(pixels[i + c])
            sum[c] += v
            squares[c] += v * v
        }
    }
    let n = Double(width * height)
    let mean = sum.map { $0 / n }
    let spread = (0..<3).map { (squares[$0] / n - mean[$0] * mean[$0]).squareRoot() }
    print(String(data: try! JSONSerialization.data(withJSONObject: ["mean": mean, "spread": spread, "size": [width, height]]), encoding: .utf8)!)
}

let args = CommandLine.arguments
switch args.count > 1 ? args[1] : "" {
case "backdrop": backdrop()
case "click": click(number(2), number(3))
case "scroll": scroll(number(2), number(3), Int32(number(4)))
case "front": print(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "")
case "bar": bar(pid_t(number(2)))
case "barframe": barFrame(pid_t(number(2)))
case "find": find(pid_t(number(2)), args.count > 3 ? args[3] : "")
case "scale": scale(args.count > 2 ? args[2] : "")
case "crop": crop(args.count > 2 ? args[2] : "", Int(number(3)), Int(number(4)), Int(number(5)), Int(number(6)), args.count > 7 ? args[7] : "")
case "sample": sample(args.count > 2 ? args[2] : "", Int(number(3)), Int(number(4)), Int(number(5)), Int(number(6)))
default: fail("usage: qa-helper backdrop | click X Y | scroll X Y LINES | front | bar PID | barframe PID | find PID TEXT | scale PNG | crop PNG X Y W H OUT | sample PNG X Y W H")
}
