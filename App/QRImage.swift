//
//  QRImage.swift
//  RelayPony
//
//  Generates a QR code image from a string using CoreImage, no third-party dependency.
//

import UIKit
import CoreImage.CIFilterBuiltins

enum QRImage {
    static func generate(from string: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        // The generator output is tiny (one pixel per module); scale it up crisply.
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        let context = CIContext()
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
