import CoreGraphics
import Foundation
import Vision

public struct BarcodeResult: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let payload: String
    public let symbology: String

    public init(id: UUID, payload: String, symbology: String) {
        self.id = id
        self.payload = payload
        self.symbology = symbology
    }
}

public enum BarcodeService {
    @MainActor
    public static func detect(image: CGImage) async throws -> [BarcodeResult] {
        var request = DetectBarcodesRequest()
        let desired: [BarcodeSymbology] = [.qr, .microQR, .ean13, .code128, .dataMatrix]
        request.symbologies = desired.filter { request.supportedSymbologies.contains($0) }
        let observations = try await request.perform(on: image)
        return observations.compactMap { observation in
            guard let payload = observation.payloadString, !payload.isEmpty else { return nil }
            return BarcodeResult(
                id: observation.uuid,
                payload: payload,
                symbology: String(describing: observation.symbology)
            )
        }
    }
}
