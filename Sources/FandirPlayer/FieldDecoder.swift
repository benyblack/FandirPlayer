import CFandir
import CoreMedia
import CoreVideo

/// The portable decoder emits presentation-ordered frames. Only NV12 surface
/// ownership and the conversion to Core Media timestamps belong in this adapter.
final class FieldDecoder: PictureDecoder {
    private let fields: OpaquePointer
    private var pictures = PictureBuffers()
    private var pool: CVPixelBufferPool?
    private var started = false
    private var dimensions: (Int, Int, Bool)?
    let hardware = false

    init() throws {
        guard let fields = fp_fields_create() else { throw PlayerError("Cannot create field decoder") }
        self.fields = fields
    }

    deinit { fp_fields_destroy(fields) }

    func decode(_ input: FPSample) throws -> [CMSampleBuffer] {
        guard started || input.key_frame != 0 else { return [] }
        started = true
        var sample = input
        try check(fp_fields_send(fields, &sample), "Decode fields")
        return try receive()
    }

    func drain() throws -> [CMSampleBuffer] {
        try check(fp_fields_send(fields, nil), "Drain fields")
        return try receive()
    }

    private func receive() throws -> [CMSampleBuffer] {
        var frames: [CMSampleBuffer] = []
        var picture = FPPicture()
        while true {
            let code = fp_fields_receive(fields, &picture)
            if code == 0 { return frames }
            if code < 0 { try check(code, "Deinterlace") }
            let image = try surface(picture)
            frames.append(try pictures.make(image, pts: CMTime(value: picture.pts_us, timescale: 1_000_000),
                duration: CMTime(value: picture.duration_us, timescale: 1_000_000)))
        }
    }

    private func surface(_ picture: FPPicture) throws -> CVPixelBuffer {
        let w = Int(picture.width), h = Int(picture.height)
        let full = picture.full_range != 0
        if let dimensions, dimensions != (w, h, full) { throw PlayerError("Video format changed") }
        if pool == nil {
            let format = full ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                              : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: format,
                kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                kCVPixelBufferMetalCompatibilityKey: true
            ]
            try check(CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool), "Create surface pool")
            dimensions = (w, h, full)
        }
        guard let pool else { throw PlayerError("Missing surface pool") }
        var pixel: CVPixelBuffer?
        try check(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixel), "Allocate surface")
        guard let pixel else { throw PlayerError("No surface") }
        try check(CVPixelBufferLockBaseAddress(pixel, []), "Lock surface")
        defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
        try check(fp_fields_copy_nv12(fields,
            CVPixelBufferGetBaseAddressOfPlane(pixel, 0)?.assumingMemoryBound(to: UInt8.self),
            Int32(CVPixelBufferGetBytesPerRowOfPlane(pixel, 0)),
            CVPixelBufferGetBaseAddressOfPlane(pixel, 1)?.assumingMemoryBound(to: UInt8.self),
            Int32(CVPixelBufferGetBytesPerRowOfPlane(pixel, 1))), "Copy fields")
        if picture.bt709 != 0 {
            CVBufferSetAttachment(pixel, kCVImageBufferYCbCrMatrixKey,
                kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        }
        return pixel
    }
}
