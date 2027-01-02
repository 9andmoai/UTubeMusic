import AVFoundation

/// A long recording in pieces of about five seconds, in one quality.
struct SoundPieces: Decodable, Equatable {
    let url: String
    let bitrate: Int
    let codecs: String
}

/// A list of the qualities, made on the phone. iOS can start with the first piece of a recording instead
/// of looking through the whole file, and takes the lighter quality while the connection is weak.
final class SoundPiecesList: NSObject, AVAssetResourceLoaderDelegate {
    let address = URL(string: "utubemusic-pieces://sound/list.m3u8")!
    let text: String
    let lightFirst: Bool

    init?(_ pieces: [SoundPieces], lightFirst: Bool) {
        let usable = pieces.filter { piece in
            guard let url = URL(string: piece.url), url.scheme == "https", url.host?.hasSuffix(".googlevideo.com") == true else { return false }
            return piece.bitrate > 0 && !(piece.url + piece.codecs).contains(where: { $0.isNewline || $0 == "\"" })
        }.sorted { lightFirst ? $0.bitrate < $1.bitrate : $0.bitrate > $1.bitrate }
        guard !usable.isEmpty else { return nil }
        self.lightFirst = lightFirst
        text = "#EXTM3U\n" + usable.map { "#EXT-X-STREAM-INF:BANDWIDTH=\($0.bitrate),CODECS=\"\($0.codecs)\"\n\($0.url)\n" }.joined()
    }
    /// The player item does not keep this list alive, so its owner must.
    func attach(to item: AVPlayerItem) {
        (item.asset as? AVURLAsset)?.resourceLoader.setDelegate(self, queue: .main)
        item.startsOnFirstEligibleVariant = lightFirst
    }
    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard request.request.url == address else { return false }
        let data = Data(text.utf8)
        if let information = request.contentInformationRequest {
            information.contentType = "public.m3u-playlist"
            information.contentLength = Int64(data.count)
            information.isByteRangeAccessSupported = true
        }
        if let wanted = request.dataRequest {
            let start = min(max(0, Int(wanted.requestedOffset)), data.count)
            let end = wanted.requestsAllDataToEndOfResource ? data.count : min(start + wanted.requestedLength, data.count)
            wanted.respond(with: data.subdata(in: start..<end))
        }
        request.finishLoading()
        return true
    }
}
