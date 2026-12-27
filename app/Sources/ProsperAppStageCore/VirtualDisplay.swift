// The classes, the order of the calls and the traps of CGVirtualDisplay come from Cua Driver
// (libs/cua-driver/rust/crates/platform-macos/src/virtual_display.rs). Its notice:
//
// MIT License
//
// Copyright (c) 2026 Cua AI, Inc.
//
// Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated
// documentation files (the "Software"), to deal in the Software without restriction, including without limitation the
// rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit
// persons to whom the Software is furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all copies or substantial portions of the
// Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE
// WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
// COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
// OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
import CoreGraphics
import Darwin
import Foundation
import ObjectiveC

/// #3061: the real display, through CoreGraphics' private CGVirtualDisplay. It lives as long as this object holds it, and
/// goes with its process however that ends. Everything is looked up by name; `missing()` comes before `make`.
package final class VirtualDisplayMaker: StageDisplayMaking, @unchecked Sendable {
    private typealias Object = UnsafeMutableRawPointer
    private var held: Object?
    private var changed: (@Sendable () -> Void)?

    package init() {}

    /// Class, selector and its types without the offsets. A call with another type would crash or pass rubbish.
    static let wanted: [(name: String, selector: String, types: [String])] = [
        ("CGVirtualDisplayDescriptor", "setName:", ["v@:@"]),
        ("CGVirtualDisplayDescriptor", "setMaxPixelsWide:", ["v@:I"]),
        ("CGVirtualDisplayDescriptor", "setMaxPixelsHigh:", ["v@:I"]),
        ("CGVirtualDisplayDescriptor", "setSizeInMillimeters:", ["v@:{CGSize=dd}"]),
        ("CGVirtualDisplayDescriptor", "setWhitePoint:", ["v@:{CGPoint=dd}"]),
        ("CGVirtualDisplayDescriptor", "setRedPrimary:", ["v@:{CGPoint=dd}"]),
        ("CGVirtualDisplayDescriptor", "setGreenPrimary:", ["v@:{CGPoint=dd}"]),
        ("CGVirtualDisplayDescriptor", "setBluePrimary:", ["v@:{CGPoint=dd}"]),
        ("CGVirtualDisplayDescriptor", "setVendorID:", ["v@:I"]),
        ("CGVirtualDisplayDescriptor", "setProductID:", ["v@:I"]),
        ("CGVirtualDisplayDescriptor", "setSerialNum:", ["v@:I"]),
        ("CGVirtualDisplayDescriptor", "setQueue:", ["v@:@"]),
        ("CGVirtualDisplaySettings", "setHiDPI:", ["v@:I"]),
        ("CGVirtualDisplaySettings", "setModes:", ["v@:@"]),
        ("CGVirtualDisplayMode", "initWithWidth:height:refreshRate:", ["@@:IId"]),
        ("CGVirtualDisplay", "initWithDescriptor:", ["@@:@"]),
        ("CGVirtualDisplay", "applySettings:", ["B@:@", "c@:@"]),
        ("CGVirtualDisplay", "displayID", ["I@:"]),
    ]

    /// The first of `wanted` that `types` does not know as it must be.
    static func missing(_ types: (_ name: String, _ selector: String) -> String?) -> String? {
        for w in wanted {
            guard let found = types(w.name, w.selector), w.types.contains(found.filter { !$0.isNumber }) else { return "\(w.name) \(w.selector)" }
        }
        return nil
    }

    package func missing() -> String? {
        if Self.sendAddress == nil { return "objc_msgSend" }
        return Self.missing { name, selector in
            guard let method = NSClassFromString(name).flatMap({ class_getInstanceMethod($0, NSSelectorFromString(selector)) }),
                  let types = method_getTypeEncoding(method) else { return nil }
            return String(cString: types)
        }
    }

    package func displays() -> [StageDisplay] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32), count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
        func whole(_ n: CGFloat) -> Int { Int(exactly: n.rounded()) ?? 0 }
        return ids.prefix(Int(min(count, 32))).map { id in
            let b = CGDisplayBounds(id)
            return StageDisplay(id: id, vendor: CGDisplayVendorNumber(id), product: CGDisplayModelNumber(id), serial: CGDisplaySerialNumber(id),
                                isMain: CGMainDisplayID() == id, isMirrored: CGDisplayIsInMirrorSet(id) != 0, isAsleep: CGDisplayIsAsleep(id) != 0,
                                x: whole(b.minX), y: whole(b.minY), width: whole(b.width), height: whole(b.height))
        }
    }

    /// #3108: a look at the window server, without a question to the person.
    package func isLocked() -> Bool { Self.isLocked(CGSessionCopyCurrentDictionary() as? [String: Any]) }
    /// macOS leaves the key out while the Mac is not locked (ScreenGate.reading in ProsperClipboard).
    static func isLocked(_ session: [String: Any]?) -> Bool { session?["CGSSessionScreenIsLocked"] as? Bool ?? false }

    package func make(_ order: StageOrder) -> UInt32? {
        guard held == nil, missing() == nil else { return nil }
        return autoreleasepool {
            guard let descriptor = Self.new("CGVirtualDisplayDescriptor") else { return nil }
            defer { Self.release(descriptor) }
            let name = "Prosper app blocks" as NSString, queue = DispatchQueue.global(qos: .userInitiated) as AnyObject
            let width = StageOrder.width, height = StageOrder.height
            Self.set(descriptor, "setName:", Unmanaged.passUnretained(name).toOpaque())
            Self.set(descriptor, "setMaxPixelsWide:", width)
            Self.set(descriptor, "setMaxPixelsHigh:", height)
            Self.set(descriptor, "setSizeInMillimeters:", 25.4 * Double(width) / 110, 25.4 * Double(height) / 110)
            Self.set(descriptor, "setWhitePoint:", 0.3125, 0.3291)
            Self.set(descriptor, "setRedPrimary:", 0.6797, 0.3203)
            Self.set(descriptor, "setGreenPrimary:", 0.2559, 0.6983)
            Self.set(descriptor, "setBluePrimary:", 0.1494, 0.0557)
            Self.set(descriptor, "setVendorID:", StageOrder.vendor)
            Self.set(descriptor, "setProductID:", StageOrder.product)
            Self.set(descriptor, "setSerialNum:", order.serial)
            Self.set(descriptor, "setQueue:", Unmanaged.passUnretained(queue).toOpaque())
            typealias Init = @convention(c) (Object, Selector, Object) -> Object?
            guard let empty = Self.alloc("CGVirtualDisplay"),
                  let display = Self.call(Init.self)(empty, NSSelectorFromString("initWithDescriptor:"), descriptor) else { return nil }
            typealias Number = @convention(c) (Object, Selector) -> UInt32
            guard Self.apply(display, width, height) else { Self.release(display); return nil }
            let id = Self.call(Number.self)(display, NSSelectorFromString("displayID"))
            guard id != 0 else { Self.release(display); return nil }
            held = display
            return id
        }
    }

    package func letGo() {
        guard let display = held else { return }
        held = nil
        autoreleasepool { Self.release(display) }
    }

    package func watch(_ changed: @escaping @Sendable () -> Void) {
        let first = self.changed == nil
        self.changed = changed
        guard first else { return }
        // macOS calls this on the main run loop, which the helper turns for its whole life; so the maker stays that long too.
        CGDisplayRegisterReconfigurationCallback({ _, _, maker in
            guard let maker else { return }
            Unmanaged<VirtualDisplayMaker>.fromOpaque(maker).takeUnretainedValue().changed?()
        }, Unmanaged.passRetained(self).toOpaque())
    }

    // MARK: Calls by name

    /// One mode, one pixel a point.
    private static func apply(_ display: Object, _ width: UInt32, _ height: UInt32) -> Bool {
        guard let settings = new("CGVirtualDisplaySettings") else { return false }
        defer { release(settings) }
        typealias Init = @convention(c) (Object, Selector, UInt32, UInt32, Double) -> Object?
        guard let empty = alloc("CGVirtualDisplayMode"),
              let mode = call(Init.self)(empty, NSSelectorFromString("initWithWidth:height:refreshRate:"), width, height, 60) else { return false }
        let modes = NSArray(object: Unmanaged<AnyObject>.fromOpaque(mode).takeRetainedValue())
        set(settings, "setHiDPI:", 0)
        set(settings, "setModes:", Unmanaged.passUnretained(modes).toOpaque())
        typealias Apply = @convention(c) (Object, Selector, Object) -> Bool
        return withExtendedLifetime(modes) { call(Apply.self)(display, NSSelectorFromString("applySettings:"), settings) }
    }

    nonisolated(unsafe) private static let sendAddress = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "objc_msgSend")   // RTLD_DEFAULT
    /// Only after `missing()` said nil, which looks at the address too.
    private static func call<T>(_ type: T.Type) -> T { unsafeBitCast(sendAddress!, to: type) }
    private static func object(_ name: String, _ selector: String) -> Object? {
        guard let type = NSClassFromString(name) else { return nil }
        typealias Make = @convention(c) (Object, Selector) -> Object?
        return call(Make.self)(Unmanaged.passUnretained(type as AnyObject).toOpaque(), NSSelectorFromString(selector))
    }
    private static func new(_ name: String) -> Object? { object(name, "new") }
    private static func alloc(_ name: String) -> Object? { object(name, "alloc") }
    private static func release(_ object: Object) { Unmanaged<AnyObject>.fromOpaque(object).release() }
    private static func set(_ object: Object, _ selector: String, _ value: UInt32) {
        typealias Set = @convention(c) (Object, Selector, UInt32) -> Void
        call(Set.self)(object, NSSelectorFromString(selector), value)
    }
    private static func set(_ object: Object, _ selector: String, _ value: Object) {
        typealias Set = @convention(c) (Object, Selector, Object) -> Void
        call(Set.self)(object, NSSelectorFromString(selector), value)
    }
    /// A CGPoint or a CGSize: both are two doubles and passed alike.
    private static func set(_ object: Object, _ selector: String, _ a: Double, _ b: Double) {
        typealias Set = @convention(c) (Object, Selector, CGPoint) -> Void
        call(Set.self)(object, NSSelectorFromString(selector), CGPoint(x: a, y: b))
    }
}
