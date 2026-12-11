import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins

/// 二维码本地生成（CIFilter qrCodeGenerator，不联网、不调上游取图）。
/// 网易 / 酷狗 / 波点用这个；QQ ptqrshow 与汽水上游直接给图的走 qrImageData。
struct QRCodeImage: View {
    let content: String
    var size: CGFloat = 220

    var body: some View {
        if let image = Self.makeImage(content: content) {
            Image(uiImage: image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
        } else {
            Rectangle()
                .fill(Color.secondary.opacity(0.2))
                .frame(width: size, height: size)
                .overlay(Text("二维码生成失败").font(.caption).foregroundColor(.secondary))
        }
    }

    /// 生成放大的二维码 UIImage（最近邻放大，扫码器可读）
    static func makeImage(content: String) -> UIImage? {
        guard let data = content.data(using: .utf8) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        // 放大到 660px（3 倍于显示尺寸，保证清晰）
        let scale = 660.0 / output.extent.width
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext()
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// 上游直接给图的二维码（QQ ptqrshow 图片 / 汽水 base64 PNG）
struct QRImageDataView: View {
    let data: Data
    var size: CGFloat = 220

    var body: some View {
        if let uiImage = UIImage(data: data) {
            Image(uiImage: uiImage)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .background(Color.white)
        } else {
            Rectangle()
                .fill(Color.secondary.opacity(0.2))
                .frame(width: size, height: size)
                .overlay(Text("二维码加载失败").font(.caption).foregroundColor(.secondary))
        }
    }
}
