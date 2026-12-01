import Foundation
import AVFoundation
import CoreMedia
import CoreVideo

@main
struct HDRSourceProbe {
    @MainActor static func main() async throws {
        print("OS: \(ProcessInfo.processInfo.operatingSystemVersionString)")
        print("HDR eligible: \(AVPlayer.eligibleForHDRPlayback)")
        for path in CommandLine.arguments.dropFirst() {
            let url = URL(fileURLWithPath: path)
            let asset = AVURLAsset(url: url)
            let advertised = try await asset.loadTracks(withMediaCharacteristic: .containsHDRVideo)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            print("SOURCE \(url.lastPathComponent): HDR tracks=\(advertised.count), video tracks=\(tracks.count)")
            for track in tracks {
                let formats = try await track.load(.formatDescriptions)
                for format in formats {
                    let code = CMFormatDescriptionGetMediaSubType(format)
                    let codec = String(bytes: [24, 16, 8, 0].map { UInt8((code >> $0) & 0xff) }, encoding: .ascii) ?? String(code)
                    print("SOURCE FORMAT \(codec): \(String(describing: CMFormatDescriptionGetExtensions(format)))")
                    print("SOURCE TRANSFER: \(String(describing: CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction)))")
                }
                for pixelFormat in [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange] {
                    let reader = try AVAssetReader(asset: asset)
                    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat])
                    guard reader.canAdd(output) else { print("READER cannot add \(pixelFormat)"); continue }
                    reader.add(output)
                    guard reader.startReading() else { print("READER start failed: \(String(describing: reader.error))"); continue }
                    if let sample = output.copyNextSampleBuffer(), let image = CMSampleBufferGetImageBuffer(sample) {
                        print("DECODED \(pixelFormat): \(String(describing: CVBufferCopyAttachments(image, .shouldPropagate)))")
                    } else {
                        print("READER no frame: \(String(describing: reader.error))")
                    }
                    reader.cancelReading()
                }
            }
        }
    }
}
