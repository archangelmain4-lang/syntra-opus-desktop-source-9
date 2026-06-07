//
//  WindowCaptureManager.swift
//  Syntra
//
//  Screen/context capture for macOS 12.5+. Uses CoreGraphics + Vision so normal
//  prompts can include selected text, visible screen text, and cursor context.
//

import AppKit
import CoreGraphics
import Vision

struct CaptureTextResult {
    let text: String
    let boundingBoxRaw: CGRect
}

struct ScreenContextSnapshot {
    let image: CGImage
    let windowBounds: CGRect?
    let cursorLocation: CGPoint
    let ownerName: String
    let windowTitle: String
}

extension NSWorkspace {
    func windowBehindSyntraDetails() -> (AXUIElement, CGWindowID, CGRect, String, String)? {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        for window in windows {
            guard let ownerPID = window[kCGWindowOwnerPID as String] as? pid_t,
                  ownerPID != currentPID,
                  let layer = window[kCGWindowLayer as String] as? Int,
                  layer == 0,
                  let windowID = window[kCGWindowNumber as String] as? CGWindowID,
                  let boundsDict = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width > 80,
                  bounds.height > 60 else { continue }

            let appElement = AXUIElementCreateApplication(ownerPID)
            let ownerName = window[kCGWindowOwnerName as String] as? String ?? "Active app"
            let title = window[kCGWindowName as String] as? String ?? ""
            return (appElement, windowID, bounds, ownerName, title)
        }

        return nil
    }

    func windowBehindSyntra() -> (AXUIElement, CGWindowID)? {
        guard let (element, windowID, _, _, _) = windowBehindSyntraDetails() else { return nil }
        return (element, windowID)
    }
}

class WindowCaptureManager {
    static let shared = WindowCaptureManager()
    private init() {}

    func captureMainDisplay() async -> CGImage? {
        if let image = CGWindowListCreateImage(.infinite, [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID, [.bestResolution, .nominalResolution]) {
            return image
        }
        return CGDisplayCreateImage(CGMainDisplayID())
    }

    /// Captures the real app/window underneath Syntra without hiding the Syntra
    /// overlay. This removes visible flicker while still giving AI
    /// the website/document/image the user is looking at.
    func captureWindowBehindSyntra() async -> CGImage? {
        guard let (_, windowID, _, _, _) = NSWorkspace.shared.windowBehindSyntraDetails() else { return nil }
        return CGWindowListCreateImage(
            .null,
            [.optionIncludingWindow],
            windowID,
            [.bestResolution, .nominalResolution, .boundsIgnoreFraming]
        )
    }

    func captureContextBehindSyntra() async -> ScreenContextSnapshot? {
        let cursor = NSEvent.mouseLocation
        if let (_, windowID, bounds, ownerName, title) = NSWorkspace.shared.windowBehindSyntraDetails(),
           let image = CGWindowListCreateImage(.null, [.optionIncludingWindow], windowID, [.bestResolution, .nominalResolution, .boundsIgnoreFraming]) {
            return ScreenContextSnapshot(image: image, windowBounds: bounds, cursorLocation: cursor, ownerName: ownerName, windowTitle: title)
        }
        let region = cursorRegionBounds(around: cursor)
        if let image = CGWindowListCreateImage(region, [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID, [.bestResolution, .nominalResolution]) {
            return ScreenContextSnapshot(image: image, windowBounds: region, cursorLocation: cursor, ownerName: "Screen area", windowTitle: "Cursor region")
        }
        return nil
    }

    private func cursorRegionBounds(around cursor: CGPoint) -> CGRect {
        let quartzCursor = quartzPoint(fromAppKitMouseLocation: cursor)
        let screen = NSScreen.screens.first(where: { NSMouseInRect(cursor, $0.frame, false) })?.frame
            ?? NSScreen.main?.frame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let quartzScreenMin = quartzPoint(fromAppKitMouseLocation: CGPoint(x: screen.minX, y: screen.maxY))
        let width = min(screen.width, 1180)
        let height = min(screen.height, 820)
        var rect = CGRect(x: quartzCursor.x - width * 0.34, y: quartzCursor.y - height * 0.28, width: width, height: height)
        rect.origin.x = min(max(rect.origin.x, quartzScreenMin.x), quartzScreenMin.x + screen.width - width)
        rect.origin.y = min(max(rect.origin.y, quartzScreenMin.y), quartzScreenMin.y + screen.height - height)
        return rect
    }

    func jpegData(from cgImage: CGImage, maxDimension: CGFloat = 1600, cursorLocation: CGPoint? = nil, sourceBounds: CGRect? = nil) -> Data? {
        let sourceWidth = CGFloat(cgImage.width)
        let sourceHeight = CGFloat(cgImage.height)
        let scale = min(1, maxDimension / max(sourceWidth, sourceHeight))
        let targetSize = NSSize(width: sourceWidth * scale, height: sourceHeight * scale)
        let image = NSImage(size: targetSize)
        image.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        NSImage(cgImage: cgImage, size: NSSize(width: sourceWidth, height: sourceHeight))
            .draw(in: NSRect(origin: .zero, size: targetSize))

        if let cursorLocation, let sourceBounds {
            let quartzCursor = quartzPoint(fromAppKitMouseLocation: cursorLocation)
            let x = (quartzCursor.x - sourceBounds.minX) * (targetSize.width / max(sourceBounds.width, 1))
            let yFromTop = (quartzCursor.y - sourceBounds.minY) * (targetSize.height / max(sourceBounds.height, 1))
            let y = targetSize.height - yFromTop
            if x >= 0, y >= 0, x <= targetSize.width, y <= targetSize.height {
                let radius: CGFloat = 18
                let rect = NSRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)
                NSColor.white.withAlphaComponent(0.92).setFill()
                NSBezierPath(ovalIn: rect.insetBy(dx: -2, dy: -2)).fill()
                NSColor.systemBlue.setStroke()
                let ring = NSBezierPath(ovalIn: rect)
                ring.lineWidth = 4
                ring.stroke()
                NSColor.systemBlue.withAlphaComponent(0.20).setFill()
                NSBezierPath(ovalIn: rect.insetBy(dx: 5, dy: 5)).fill()
            }
        }

        image.unlockFocus()
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.72])
    }

    private func quartzPoint(fromAppKitMouseLocation point: CGPoint) -> CGPoint {
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }) else { return point }
        let localYFromBottom = point.y - screen.frame.minY
        let quartzY = screen.frame.minY + (screen.frame.height - localYFromBottom)
        return CGPoint(x: point.x, y: quartzY)
    }

    func performOCR(on image: CGImage) async -> [CaptureTextResult] {
        await withCheckedContinuation { continuation in
            let request = VNRecognizeTextRequest { request, error in
                guard error == nil,
                      let observations = request.results as? [VNRecognizedTextObservation] else {
                    continuation.resume(returning: [])
                    return
                }

                let results = observations.compactMap { observation -> CaptureTextResult? in
                    guard let text = observation.topCandidates(1).first?.string,
                          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                    return CaptureTextResult(text: text, boundingBoxRaw: observation.boundingBox)
                }
                continuation.resume(returning: results)
            }
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true

            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try handler.perform([request])
                } catch {
                    continuation.resume(returning: [])
                }
            }
        }
    }

    func captureAndProcessText() async throws -> [CaptureTextResult] {
        guard let image = await captureMainDisplay() else { return [] }
        return await performOCR(on: image)
    }
}
