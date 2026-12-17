// Draws VoiceKey's app icon: swift tools/icon.swift <out.png>  (1024×1024)
import AppKit
import SwiftUI

struct Icon: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 228, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.16, green: 0.17, blue: 0.21), Color(red: 0.05, green: 0.05, blue: 0.07)], startPoint: .top, endPoint: .bottom))
            RoundedRectangle(cornerRadius: 228, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 6)
            // a message bubble with the microphone in it
            ZStack {
                RoundedRectangle(cornerRadius: 150, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 0.28, green: 0.62, blue: 1.0), Color(red: 0.0, green: 0.42, blue: 0.96)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 620, height: 470)
                Image(systemName: "mic.fill").font(.system(size: 250, weight: .semibold)).foregroundStyle(.white)
            }
            .shadow(color: .black.opacity(0.35), radius: 30, y: 18)
            .offset(y: -30)
            // three dots under it: the reply on its way
            HStack(spacing: 34) { ForEach(0..<3) { i in Circle().fill(Color.white.opacity(0.35 + 0.2 * Double(i))).frame(width: 46, height: 46) } }
                .offset(y: 330)
        }
        .frame(width: 1024, height: 1024)
    }
}

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
MainActor.assumeIsolated {
    // macOS icons sit inside an 824-point square with room around it, so they line up with the others in the Dock
    let r = ImageRenderer(content: Icon().scaleEffect(824.0 / 1024.0).frame(width: 1024, height: 1024)); r.scale = 1
    guard let img = r.nsImage, let tiff = img.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { exit(1) }
    try! png.write(to: URL(fileURLWithPath: out))
}
