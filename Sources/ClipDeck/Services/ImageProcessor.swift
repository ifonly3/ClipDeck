import CryptoKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ClipboardImageSafetyLimits {
    static let maximumFinalBytes = 32 * 1024 * 1024
    static let maximumDimension = 12_000
    static let maximumPixelCount: Int64 = 16_000_000
}

struct ImageProcessingCandidate: Sendable {
    let typeIdentifier: String
    let data: Data
}

struct ProcessedClipboardImage: Sendable {
    let data: Data
    let typeIdentifier: String
    let pixelWidth: Int
    let pixelHeight: Int
    let fingerprint: Data
    let thumbnailData: Data
    let previewData: Data?
    let additionalRepresentations: [String: Data]

    init(
        data: Data,
        typeIdentifier: String,
        pixelWidth: Int,
        pixelHeight: Int,
        fingerprint: Data,
        thumbnailData: Data,
        previewData: Data? = nil,
        additionalRepresentations: [String: Data] = [:]
    ) {
        self.data = data
        self.typeIdentifier = typeIdentifier
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.fingerprint = fingerprint
        self.thumbnailData = thumbnailData
        self.previewData = previewData
        self.additionalRepresentations = additionalRepresentations
    }
}

enum ImageProcessingFailure: Error, Equatable, Sendable {
    case cancelled
    case rawDataTooLarge
    case finalDataTooLarge
    case invalidFormat
    case dimensionsTooLarge
    case thumbnailCreationFailed
    case compatibilityEncodingFailed
}

enum ImageProcessingOutcome: Sendable {
    case success(ProcessedClipboardImage)
    case failure(ImageProcessingFailure)
}

protocol ImageProcessing: Sendable {
    func process(_ candidate: ImageProcessingCandidate) async -> ImageProcessingOutcome
}

/// Serializes memory-intensive image work away from the main actor.
actor ImageProcessor: ImageProcessing {
    struct Configuration: Sendable {
        var maximumRawBytes = 96 * 1024 * 1024
        var maximumFinalBytes = ClipboardImageSafetyLimits.maximumFinalBytes
        var maximumDimension = ClipboardImageSafetyLimits.maximumDimension
        var maximumPixelCount = ClipboardImageSafetyLimits.maximumPixelCount
        var thumbnailMaximumDimension = 320
        var previewMaximumDimension = 960
        var maximumPreviewBytes = 4 * 1024 * 1024
        var pdfMaximumRenderDimension = 2_048
        var tiffNormalizationThresholdBytes = 8 * 1024 * 1024
        var maximumCompatibilityBytes = 72 * 1024 * 1024
        var maximumCompatibilityDecodedBytes = 64 * 1024 * 1024
        var maximumOptionalPNGDecodedBytes = 16 * 1024 * 1024
        var maximumOptionalPNGBytes = 16 * 1024 * 1024

        static let `default` = Configuration()
    }

    private let configuration: Configuration

    init(configuration: Configuration = .default) {
        self.configuration = configuration
    }

    func process(_ candidate: ImageProcessingCandidate) async -> ImageProcessingOutcome {
        guard !Task.isCancelled else {
            return .failure(.cancelled)
        }

        return autoreleasepool {
            Self.processSynchronously(candidate, configuration: configuration)
        }
    }

    private nonisolated static func processSynchronously(
        _ candidate: ImageProcessingCandidate,
        configuration: Configuration
    ) -> ImageProcessingOutcome {
        guard !Task.isCancelled else {
            return .failure(.cancelled)
        }
        guard candidate.data.count <= configuration.maximumRawBytes else {
            return .failure(.rawDataTooLarge)
        }

        if UTType(candidate.typeIdentifier)?.conforms(to: .pdf) == true {
            return processPDF(candidate, configuration: configuration)
        }

        let sourceOptions = [
            kCGImageSourceShouldCache: false
        ] as CFDictionary
        guard let source = CGImageSourceCreateWithData(
            candidate.data as CFData,
            sourceOptions
        ),
        let detectedTypeIdentifier = CGImageSourceGetType(source) as String?,
        let detectedType = UTType(detectedTypeIdentifier),
        detectedType.conforms(to: .image),
        let metadata = sourceMetadata(from: source) else {
            return .failure(.invalidFormat)
        }

        let isTIFF = detectedType.conforms(to: .tiff)
        let isSingleImageTIFF = isTIFF && metadata.imageCount == 1
        guard isSingleImageTIFF || candidate.data.count <= configuration.maximumFinalBytes else {
            return .failure(.finalDataTooLarge)
        }

        guard metadata.width <= configuration.maximumDimension,
              metadata.height <= configuration.maximumDimension,
              metadata.height <= Int64.max / Int64(metadata.width),
              Int64(metadata.width) * Int64(metadata.height)
                <= configuration.maximumPixelCount else {
            return .failure(.dimensionsTooLarge)
        }

        guard !Task.isCancelled else {
            return .failure(.cancelled)
        }

        let decodedByteEstimate = estimatedDecodedBytes(
            width: metadata.width,
            height: metadata.height,
            depth: metadata.depth
        )
        let needsSourceCompatibilityRasters = !(detectedType.conforms(to: .png)
            || detectedType.conforms(to: .tiff))
        if needsSourceCompatibilityRasters,
           decodedByteEstimate > Int64(configuration.maximumCompatibilityDecodedBytes) {
            return .failure(.compatibilityEncodingFailed)
        }

        let shouldNormalizeTIFF = isSingleImageTIFF
            && candidate.data.count > min(
                configuration.maximumFinalBytes,
                max(0, configuration.tiffNormalizationThresholdBytes)
            )
            && decodedByteEstimate <= Int64(configuration.maximumCompatibilityDecodedBytes)

        let thumbnailData: Data
        let previewData: Data?
        let normalized: (data: Data, typeIdentifier: String)
        var additionalRepresentations: [String: Data] = [:]

        if shouldNormalizeTIFF || needsSourceCompatibilityRasters {
            let orientedImage = makeOrientedImage(from: source, metadata: metadata)
            guard !Task.isCancelled else {
                return .failure(.cancelled)
            }

            if let resolvedNormalized = normalizeIfUseful(
                candidate: candidate,
                source: source,
                metadata: metadata,
                orientedImage: orientedImage,
                detectedTypeIdentifier: detectedTypeIdentifier,
                isTIFF: isTIFF,
                shouldNormalizeTIFF: shouldNormalizeTIFF,
                maximumFinalBytes: configuration.maximumFinalBytes
            ) {
                normalized = resolvedNormalized
            } else {
                return .failure(.finalDataTooLarge)
            }

            guard !Task.isCancelled else {
                return .failure(.cancelled)
            }

            let renderedPreviews: (thumbnailData: Data, previewData: Data?)?
            if let orientedImage {
                renderedPreviews = makePreviewAndThumbnail(
                    from: orientedImage,
                    configuration: configuration
                )
            } else {
                renderedPreviews = makePreviewAndThumbnail(
                    from: source,
                    metadata: metadata,
                    configuration: configuration
                )
            }
            guard let renderedPreviews else {
                return .failure(.thumbnailCreationFailed)
            }
            thumbnailData = renderedPreviews.thumbnailData
            previewData = renderedPreviews.previewData

            let normalizedType = UTType(normalized.typeIdentifier)
            let alreadyHasCompatibleRepresentation = normalizedType?.conforms(to: .png) == true
                || normalizedType?.conforms(to: .tiff) == true
            if !alreadyHasCompatibleRepresentation {
                guard let compatibilityImage = orientedImage,
                      let tiffData = makeEncodedData(
                          from: compatibilityImage,
                          typeIdentifier: UTType.tiff.identifier,
                          dpiWidth: metadata.dpiWidth,
                          dpiHeight: metadata.dpiHeight
                      ),
                      tiffData.count <= configuration.maximumCompatibilityBytes else {
                    return .failure(.compatibilityEncodingFailed)
                }
                additionalRepresentations[UTType.tiff.identifier] = tiffData

                if normalized.typeIdentifier != UTType.png.identifier,
                   decodedByteEstimate
                        <= Int64(configuration.maximumOptionalPNGDecodedBytes),
                   let pngData = makeEncodedData(
                       from: compatibilityImage,
                       typeIdentifier: UTType.png.identifier,
                       dpiWidth: metadata.dpiWidth,
                       dpiHeight: metadata.dpiHeight
                   ),
                   pngData.count <= configuration.maximumOptionalPNGBytes {
                    additionalRepresentations[UTType.png.identifier] = pngData
                }
            }
        } else {
            guard candidate.data.count <= configuration.maximumFinalBytes else {
                return .failure(.finalDataTooLarge)
            }
            normalized = (candidate.data, detectedTypeIdentifier)
            guard let renderedPreviews = makePreviewAndThumbnail(
                from: source,
                metadata: metadata,
                configuration: configuration
            ) else {
                return .failure(.thumbnailCreationFailed)
            }
            thumbnailData = renderedPreviews.thumbnailData
            previewData = renderedPreviews.previewData
        }

        guard !Task.isCancelled else { return .failure(.cancelled) }
        let digest = Data(SHA256.hash(data: normalized.data))
        return .success(
            ProcessedClipboardImage(
                data: normalized.data,
                typeIdentifier: normalized.typeIdentifier,
                pixelWidth: metadata.width,
                pixelHeight: metadata.height,
                fingerprint: digest,
                thumbnailData: thumbnailData,
                previewData: previewData,
                additionalRepresentations: additionalRepresentations
            )
        )
    }

    private struct SourceImageMetadata {
        let width: Int
        let height: Int
        let depth: Int
        let dpiWidth: Double?
        let dpiHeight: Double?
        let imageCount: Int
    }

    private nonisolated static func sourceMetadata(
        from source: CGImageSource
    ) -> SourceImageMetadata? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any],
              let rawWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let rawHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              rawWidth > 0,
              rawHeight > 0 else {
            return nil
        }

        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let swapsAxes = (5...8).contains(orientation)
        let width = swapsAxes ? rawHeight : rawWidth
        let height = swapsAxes ? rawWidth : rawHeight
        let depth = max(8, (properties[kCGImagePropertyDepth] as? NSNumber)?.intValue ?? 8)
        let rawDPIWidth = (properties[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue
        let rawDPIHeight = (properties[kCGImagePropertyDPIHeight] as? NSNumber)?.doubleValue
        let dpiWidth = swapsAxes ? rawDPIHeight : rawDPIWidth
        let dpiHeight = swapsAxes ? rawDPIWidth : rawDPIHeight
        let imageCount = CGImageSourceGetCount(source)

        return SourceImageMetadata(
            width: width,
            height: height,
            depth: depth,
            dpiWidth: dpiWidth,
            dpiHeight: dpiHeight,
            imageCount: imageCount
        )
    }

    private nonisolated static func estimatedDecodedBytes(
        width: Int,
        height: Int,
        depth: Int
    ) -> Int64 {
        let effectiveDepth = max(8, depth)
        let (bytesTimesFour, bppOverflow) = ((effectiveDepth + 7) / 8).multipliedReportingOverflow(by: 4)
        guard !bppOverflow else { return Int64.max }
        let bytesPerPixel = Int64(max(4, bytesTimesFour))
        let pixelCount = Int64(width) * Int64(height)
        let (totalBytes, totalOverflow) = pixelCount.multipliedReportingOverflow(by: bytesPerPixel)
        return totalOverflow ? Int64.max : totalBytes
    }

    private nonisolated static func makeThumbnailData(
        from source: CGImageSource,
        maximumDimension: Int
    ) -> Data? {
        guard maximumDimension > 0 else {
            return nil
        }

        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumDimension,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else {
            return nil
        }

        return makeEncodedData(from: thumbnail, typeIdentifier: UTType.png.identifier)
    }

    /// Downsamples the larger preview once from `source`, then derives the 320px
    /// list thumbnail from that preview instead of decoding a 16 MP source twice.
    private nonisolated static func makePreviewAndThumbnail(
        from source: CGImageSource,
        metadata: SourceImageMetadata,
        configuration: Configuration
    ) -> (thumbnailData: Data, previewData: Data?)? {
        let thumbMax = configuration.thumbnailMaximumDimension
        let previewMax = configuration.previewMaximumDimension
        guard thumbMax > 0 else { return nil }

        if previewMax >= thumbMax {
            guard let previewCandidateData = makeThumbnailData(
                from: source,
                maximumDimension: previewMax
            ) else {
                return nil
            }
            let previewData = previewCandidateData.count <= configuration.maximumPreviewBytes
                ? previewCandidateData
                : nil
            if max(metadata.width, metadata.height) <= thumbMax || previewMax == thumbMax {
                return (thumbnailData: previewCandidateData, previewData: previewData)
            }
            guard !Task.isCancelled else { return nil }
            let previewSourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let previewSource = CGImageSourceCreateWithData(
                previewCandidateData as CFData,
                previewSourceOptions
            ),
            let thumbnailData = makeThumbnailData(
                from: previewSource,
                maximumDimension: thumbMax
            ) else {
                return nil
            }
            return (thumbnailData: thumbnailData, previewData: previewData)
        }

        guard let thumbnailData = makeThumbnailData(
            from: source,
            maximumDimension: thumbMax
        ) else {
            return nil
        }
        guard previewMax > 0, !Task.isCancelled else {
            return (thumbnailData: thumbnailData, previewData: nil)
        }
        let thumbSourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let thumbSource = CGImageSourceCreateWithData(
            thumbnailData as CFData,
            thumbSourceOptions
        ),
        let previewCandidateData = makeThumbnailData(
            from: thumbSource,
            maximumDimension: previewMax
        ),
        previewCandidateData.count <= configuration.maximumPreviewBytes else {
            return (thumbnailData: thumbnailData, previewData: nil)
        }
        return (thumbnailData: thumbnailData, previewData: previewCandidateData)
    }

    private nonisolated static func makePreviewAndThumbnail(
        from orientedImage: CGImage,
        configuration: Configuration
    ) -> (thumbnailData: Data, previewData: Data?)? {
        let thumbMax = configuration.thumbnailMaximumDimension
        let previewMax = configuration.previewMaximumDimension
        guard thumbMax > 0 else { return nil }

        if previewMax >= thumbMax {
            guard let previewImage = downsampleCGImage(
                orientedImage,
                maximumDimension: previewMax
            ),
            let previewCandidateData = makeEncodedData(
                from: previewImage,
                typeIdentifier: UTType.png.identifier
            ) else {
                return nil
            }
            let previewData = previewCandidateData.count <= configuration.maximumPreviewBytes
                ? previewCandidateData
                : nil
            if max(previewImage.width, previewImage.height) <= thumbMax || previewMax == thumbMax {
                return (thumbnailData: previewCandidateData, previewData: previewData)
            }
            guard !Task.isCancelled,
                  let thumbImage = downsampleCGImage(previewImage, maximumDimension: thumbMax),
                  let thumbnailData = makeEncodedData(
                      from: thumbImage,
                      typeIdentifier: UTType.png.identifier
                  ) else {
                return nil
            }
            return (thumbnailData: thumbnailData, previewData: previewData)
        }

        guard let thumbImage = downsampleCGImage(orientedImage, maximumDimension: thumbMax),
              let thumbnailData = makeEncodedData(
                  from: thumbImage,
                  typeIdentifier: UTType.png.identifier
              ) else {
            return nil
        }
        guard previewMax > 0, !Task.isCancelled,
              let previewImage = downsampleCGImage(thumbImage, maximumDimension: previewMax),
              let previewCandidateData = makeEncodedData(
                  from: previewImage,
                  typeIdentifier: UTType.png.identifier
              ),
              previewCandidateData.count <= configuration.maximumPreviewBytes else {
            return (thumbnailData: thumbnailData, previewData: nil)
        }
        return (thumbnailData: thumbnailData, previewData: previewCandidateData)
    }

    private nonisolated static func downsampleCGImage(
        _ image: CGImage,
        maximumDimension: Int
    ) -> CGImage? {
        guard maximumDimension > 0 else { return nil }
        let longestSide = max(image.width, image.height)
        if longestSide <= maximumDimension {
            return image
        }
        let scale = Double(maximumDimension) / Double(longestSide)
        let targetWidth = max(1, Int((Double(image.width) * scale).rounded()))
        let targetHeight = max(1, Int((Double(image.height) * scale).rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: targetWidth,
                  height: targetHeight,
                  bitsPerComponent: 8,
                  bytesPerRow: targetWidth * 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        return context.makeImage()
    }

    /// ImageIO's transform also handles mirrored EXIF orientations, and using
    /// the original longest side preserves every source pixel at full size.
    private nonisolated static func makeOrientedImage(
        from source: CGImageSource,
        metadata: SourceImageMetadata
    ) -> CGImage? {
        guard !Task.isCancelled else {
            return nil
        }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(metadata.width, metadata.height),
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }

    private nonisolated static func normalizeIfUseful(
        candidate: ImageProcessingCandidate,
        source: CGImageSource,
        metadata: SourceImageMetadata,
        orientedImage: CGImage?,
        detectedTypeIdentifier: String,
        isTIFF: Bool,
        shouldNormalizeTIFF: Bool,
        maximumFinalBytes: Int
    ) -> (data: Data, typeIdentifier: String)? {
        guard isTIFF else {
            guard candidate.data.count <= maximumFinalBytes else {
                return nil
            }
            return (candidate.data, detectedTypeIdentifier)
        }

        // Preserve multi-page/multi-image TIFFs intact so pages 2..N are not lost.
        guard shouldNormalizeTIFF, CGImageSourceGetCount(source) == 1 else {
            guard candidate.data.count <= maximumFinalBytes else {
                return nil
            }
            return (candidate.data, detectedTypeIdentifier)
        }

        if let image = orientedImage,
           let pngData = makeEncodedData(
               from: image,
               typeIdentifier: UTType.png.identifier,
               dpiWidth: metadata.dpiWidth,
               dpiHeight: metadata.dpiHeight
           ),
           pngData.count <= maximumFinalBytes,
           pngData.count < candidate.data.count {
            return (pngData, UTType.png.identifier)
        }

        guard candidate.data.count <= maximumFinalBytes else {
            return nil
        }
        return (candidate.data, detectedTypeIdentifier)
    }

    private nonisolated static func makeEncodedData(
        from image: CGImage,
        typeIdentifier: String,
        dpiWidth: Double? = nil,
        dpiHeight: Double? = nil
    ) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            typeIdentifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        var properties: [CFString: Any] = [
            kCGImagePropertyOrientation: 1
        ]
        if let dpiWidth, dpiWidth.isFinite, dpiWidth > 72.0 {
            properties[kCGImagePropertyDPIWidth] = dpiWidth
        }
        if let dpiHeight, dpiHeight.isFinite, dpiHeight > 72.0 {
            properties[kCGImagePropertyDPIHeight] = dpiHeight
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }

        return output as Data
    }

    private nonisolated static func processPDF(
        _ candidate: ImageProcessingCandidate,
        configuration: Configuration
    ) -> ImageProcessingOutcome {
        guard candidate.data.count <= configuration.maximumFinalBytes else {
            return .failure(.finalDataTooLarge)
        }
        let renderedImage: CGImage
        let renderScale: CGFloat
        switch renderFirstPDFPage(candidate.data, configuration: configuration) {
        case .success(let rendered):
            renderedImage = rendered.image
            renderScale = rendered.scale
        case .failure(let failure):
            return .failure(failure)
        }
        let pdfDPI = Double(72.0 * renderScale)
        guard let pngData = makeEncodedData(
                  from: renderedImage,
                  typeIdentifier: UTType.png.identifier,
                  dpiWidth: pdfDPI,
                  dpiHeight: pdfDPI
              ),
              pngData.count <= configuration.maximumCompatibilityBytes,
              let previews = makePreviewAndThumbnail(
                  from: renderedImage,
                  configuration: configuration
              ) else {
            return .failure(.compatibilityEncodingFailed)
        }
        guard !Task.isCancelled else { return .failure(.cancelled) }
        return .success(ProcessedClipboardImage(
            data: candidate.data,
            typeIdentifier: UTType.pdf.identifier,
            pixelWidth: renderedImage.width,
            pixelHeight: renderedImage.height,
            fingerprint: Data(SHA256.hash(data: candidate.data)),
            thumbnailData: previews.thumbnailData,
            previewData: previews.previewData,
            additionalRepresentations: [UTType.png.identifier: pngData]
        ))
    }

    /// Rasterizes page one of a PDF within the decode budget. Shared by capture
    /// and by rebuilding a dropped compatibility raster, so both match.
    private nonisolated static func renderFirstPDFPage(
        _ data: Data,
        configuration: Configuration
    ) -> Result<(image: CGImage, scale: CGFloat), ImageProcessingFailure> {
        guard let provider = CGDataProvider(data: data as CFData),
              let document = CGPDFDocument(provider),
              !document.isEncrypted || document.isUnlocked,
              let page = document.page(at: 1) else {
            return .failure(.invalidFormat)
        }
        let bounds = page.getBoxRect(.cropBox)
        guard bounds.origin.x.isFinite, bounds.origin.y.isFinite,
              abs(bounds.origin.x) <= 100_000, abs(bounds.origin.y) <= 100_000,
              bounds.width.isFinite, bounds.height.isFinite,
              bounds.width > 0, bounds.height > 0,
              bounds.width <= 100_000, bounds.height <= 100_000,
              configuration.pdfMaximumRenderDimension > 0 else {
            return .failure(.dimensionsTooLarge)
        }
        let rotation = ((page.rotationAngle % 360) + 360) % 360
        let swapsAxes = rotation == 90 || rotation == 270
        let pageWidth = swapsAxes ? bounds.height : bounds.width
        let pageHeight = swapsAxes ? bounds.width : bounds.height
        let longestSide = min(configuration.pdfMaximumRenderDimension, configuration.maximumDimension)
        // Two pixels per PDF point is sharp at typical document sizes. Limit
        // the raster to 2048px and the existing decode budget before allocation.
        let scale = min(2, CGFloat(longestSide) / max(pageWidth, pageHeight))
        let width = max(1, Int(ceil(pageWidth * scale)))
        let height = max(1, Int(ceil(pageHeight * scale)))
        let pixelCount = Int64(width) * Int64(height)
        guard width <= configuration.maximumDimension,
              height <= configuration.maximumDimension,
              pixelCount <= configuration.maximumPixelCount,
              pixelCount <= Int64(configuration.maximumCompatibilityDecodedBytes) / 4,
              !Task.isCancelled else {
            return .failure(Task.isCancelled ? .cancelled : .dimensionsTooLarge)
        }
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: width * 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return .failure(.thumbnailCreationFailed)
        }
        let target = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(target)
        context.saveGState()
        // Apply the raster scale explicitly: the PDF drawing transform can
        // center a small page without enlarging it when asked for a larger rect.
        context.scaleBy(x: CGFloat(width) / pageWidth, y: CGFloat(height) / pageHeight)
        context.concatenate(page.getDrawingTransform(
            .cropBox,
            rect: CGRect(x: 0, y: 0, width: pageWidth, height: pageHeight),
            rotate: 0,
            preserveAspectRatio: true
        ))
        context.drawPDFPage(page)
        context.restoreGState()
        guard !Task.isCancelled else { return .failure(.cancelled) }
        guard let image = context.makeImage() else { return .failure(.compatibilityEncodingFailed) }
        return .success((image: image, scale: scale))
    }

    /// Rebuilds compatibility rasters that history dropped to stay within its
    /// memory budget. Runs synchronously: restoring an older item is a
    /// user-initiated action, and the source image already decoded at capture.
    nonisolated static func rebuildDerivedRepresentations(
        _ types: [String],
        fromPrimary data: Data,
        typeIdentifier: String,
        configuration: Configuration = .default
    ) -> [String: Data] {
        let wanted = types.filter { $0 == UTType.png.identifier || $0 == UTType.tiff.identifier }
        guard !wanted.isEmpty else { return [:] }
        let image: CGImage?
        var dpiWidth: Double?
        var dpiHeight: Double?
        if UTType(typeIdentifier)?.conforms(to: .pdf) == true {
            if let rendered = try? renderFirstPDFPage(data, configuration: configuration).get() {
                image = rendered.image
                let pdfDPI = Double(72.0 * rendered.scale)
                dpiWidth = pdfDPI
                dpiHeight = pdfDPI
            } else {
                image = nil
            }
        } else if let source = CGImageSourceCreateWithData(
            data as CFData,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ), let metadata = sourceMetadata(from: source) {
            image = makeOrientedImage(from: source, metadata: metadata)
            dpiWidth = metadata.dpiWidth
            dpiHeight = metadata.dpiHeight
        } else {
            image = nil
        }
        guard let image else { return [:] }
        var rebuilt: [String: Data] = [:]
        for type in wanted {
            rebuilt[type] = makeEncodedData(
                from: image,
                typeIdentifier: type,
                dpiWidth: dpiWidth,
                dpiHeight: dpiHeight
            )
        }
        return rebuilt
    }
}
