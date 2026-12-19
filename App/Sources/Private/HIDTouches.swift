import CoreGraphics
import Darwin
import Foundation
import IOKit
import SwitchCore

/// Reads indirect trackpad touch paths directly from a gesture `CGEvent`'s underlying `IOHIDEvent`.
///
/// AppKit's `-[NSEvent _initMTTouchesFromIOHidEvent:]` caches `registryID -> deviceID` in a static
/// map table (caching a transient `0` lookup during wake as `-1` permanently) and matches it against
/// `+[NSTouchDevice touchDevices]`, which is populated once per process. When a trackpad
/// re-enumerates after sleep/wake, `NSEvent(cgEvent:)?.allTouches()` can return empty forever even
/// though the `CGEvent` still carries the full HID touch data.
///
/// Private API, so it lives here alone and fails gracefully if macOS drops the symbols; see
/// docs/adr/0003-touch-input-and-private-apis.md.
@MainActor
enum HIDTouches {
    struct Snapshot {
        let senderID: UInt64
        let surface: Size
        let paths: [HIDTouchPath]
    }

    private typealias CopyIOHIDEvent = @convention(c) (CGEvent) -> Unmanaged<CFTypeRef>?
    private typealias GetEventType = @convention(c) (CFTypeRef) -> UInt32
    private typealias GetChildren = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?
    private typealias GetIntegerValue = @convention(c) (CFTypeRef, UInt32) -> Int64
    private typealias GetFloatValue = @convention(c) (CFTypeRef, UInt32) -> Double
    private typealias GetSenderID = @convention(c) (CFTypeRef) -> UInt64

    private struct Symbols {
        let copyIOHIDEvent: CopyIOHIDEvent
        let getType: GetEventType
        let getChildren: GetChildren
        let getInteger: GetIntegerValue
        let getFloat: GetFloatValue
        let getSenderID: GetSenderID
    }

    private static let symbols: Symbols? = {
        guard let cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY),
              let iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY),
              let copySym = dlsym(cg, "CGEventCopyIOHIDEvent"),
              let typeSym = dlsym(iokit, "IOHIDEventGetType"),
              let childrenSym = dlsym(iokit, "IOHIDEventGetChildren"),
              let intSym = dlsym(iokit, "IOHIDEventGetIntegerValue"),
              let floatSym = dlsym(iokit, "IOHIDEventGetFloatValue"),
              let senderSym = dlsym(iokit, "IOHIDEventGetSenderID")
        else { return nil }
        return Symbols(
            copyIOHIDEvent: unsafeBitCast(copySym, to: CopyIOHIDEvent.self),
            getType: unsafeBitCast(typeSym, to: GetEventType.self),
            getChildren: unsafeBitCast(childrenSym, to: GetChildren.self),
            getInteger: unsafeBitCast(intSym, to: GetIntegerValue.self),
            getFloat: unsafeBitCast(floatSym, to: GetFloatValue.self),
            getSenderID: unsafeBitCast(senderSym, to: GetSenderID.self))
    }()

    /// `kIOHIDEventTypeDigitizer`
    private static let digitizerType: UInt32 = 11
    /// `kIOHIDEventFieldDigitizerX` .. `DisplayIntegrated` (`(11 << 16) | offset`)
    private static let fieldX: UInt32 = 0xb0000
    private static let fieldY: UInt32 = 0xb0001
    private static let fieldIndex: UInt32 = 0xb0005
    private static let fieldEventMask: UInt32 = 0xb0007
    private static let fieldTouch: UInt32 = 0xb0009
    private static let fieldCollection: UInt32 = 0xb0016
    private static let fieldDisplayIntegrated: UInt32 = 0xb0017

    /// Bits inside `kIOHIDEventFieldDigitizerEventMask`.
    private static let maskPosition: Int64 = 1 << 2
    private static let maskCancel: Int64 = 1 << 7
    private static let maskResting: Int64 = 1 << 9

    /// `CGEvent` integer field holding the sending HID device's IORegistry entry ID.
    private static let senderRegistryField = CGEventField(rawValue: 87)

    /// Typical MacBook trackpad size in mm, used only if neither `NSEvent` nor IORegistry has one.
    private static let defaultSurface = Size(width: 157, height: 97)

    private static var surfaces: [UInt64: Size] = [:]
    private static var lastKnownSurface: Size?

    /// Remembers the physical surface size `NSEvent` reported for this event's device.
    static func rememberSurface(_ surface: Size, for event: CGEvent) {
        guard surface.width > 0, surface.height > 0 else { return }
        lastKnownSurface = surface
        let sender = senderRegistryID(from: event)
        if sender != 0 { surfaces[sender] = surface }
    }

    /// Extracts indirect trackpad paths from `event`, or nil if the event has none or is direct touch.
    static func snapshot(from event: CGEvent) -> Snapshot? {
        guard let symbols,
              let hidEvent = symbols.copyIOHIDEvent(event)?.takeRetainedValue(),
              symbols.getType(hidEvent) == digitizerType,
              symbols.getInteger(hidEvent, fieldCollection) != 0,
              symbols.getInteger(hidEvent, fieldDisplayIntegrated) == 0
        else { return nil }

        let cgSender = senderRegistryID(from: event)
        let senderID = cgSender != 0 ? cgSender : symbols.getSenderID(hidEvent)
        guard let surface = surfaceSize(for: senderID) else { return nil }

        let children = (symbols.getChildren(hidEvent)?.takeUnretainedValue() as [AnyObject]?) ?? []
        var paths: [HIDTouchPath] = []
        paths.reserveCapacity(children.count)
        for child in children {
            guard symbols.getType(child) == digitizerType,
                  symbols.getInteger(child, fieldCollection) == 0
            else { continue }
            let mask = symbols.getInteger(child, fieldEventMask)
            paths.append(HIDTouchPath(
                index: Int(symbols.getInteger(child, fieldIndex)),
                x: symbols.getFloat(child, fieldX),
                // IOHIDEvent Y runs top-to-bottom; TouchFrame Y runs bottom-to-top like NSTouch.
                y: 1.0 - symbols.getFloat(child, fieldY),
                isTouching: symbols.getInteger(child, fieldTouch) == 1,
                isStationary: (mask & maskPosition) == 0,
                isResting: (mask & maskResting) != 0,
                isCancelled: (mask & maskCancel) != 0))
        }
        return Snapshot(senderID: senderID, surface: surface, paths: paths)
    }

    static func senderRegistryID(from event: CGEvent) -> UInt64 {
        guard let field = senderRegistryField else { return 0 }
        return UInt64(bitPattern: event.getIntegerValueField(field))
    }

    /// Surface dimensions in mm for `senderID`, or nil if IORegistry marks the device as direct touch.
    /// Failed lookups are never cached so a trackpad that is still re-attaching after wake recovers.
    private static func surfaceSize(for senderID: UInt64) -> Size? {
        if let cached = surfaces[senderID] { return cached }
        if senderID != 0 {
            let service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(senderID))
            if service != 0 {
                defer { IOObjectRelease(service) }
                if let integrated = property(service, "DisplayIntegrated") as? Bool, integrated { return nil }
                if let width = (property(service, "Sensor Surface Width") as? NSNumber)?.doubleValue,
                   let height = (property(service, "Sensor Surface Height") as? NSNumber)?.doubleValue,
                   width > 0, height > 0 {
                    // IORegistry reports sensor surface dimensions in hundredths of a millimetre.
                    let size = Size(width: width / 100, height: height / 100)
                    surfaces[senderID] = size
                    lastKnownSurface = size
                    return size
                }
            }
        }
        return lastKnownSurface ?? defaultSurface
    }

    private static func property(_ service: io_service_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
