import ReplayKit
import AVFoundation
import Network

/// Broadcast Upload Extension：只負責把系統音訊轉成 16kHz mono PCM 送給主 App。
/// 記憶體上限 50MB —— 不保留 frame、不做辨識，即轉即送。
final class SampleHandler: RPBroadcastSampleHandler {
    private var connection: NWConnection?
    private var converter: AVAudioConverter?
    private var sourceFormat: AVAudioFormat?
    private let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                              sampleRate: 16000, channels: 1,
                                              interleaved: true)!

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        let conn = NWConnection(host: "127.0.0.1", port: 8765, using: .tcp)
        conn.start(queue: .global(qos: .userInitiated))
        connection = conn
    }

    override func broadcastFinished() {
        connection?.cancel()
        connection = nil
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer,
                                      with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .audioApp, let conn = connection else { return }
        guard let pcm = convertToPCM16(sampleBuffer) else { return }
        var len = UInt32(pcm.count).bigEndian
        var packet = Data(bytes: &len, count: 4)
        packet.append(pcm)
        conn.send(content: packet, completion: .contentProcessed { _ in })
    }

    private func convertToPCM16(_ sb: CMSampleBuffer) -> Data? {
        guard let fmtDesc = CMSampleBufferGetFormatDescription(sb),
              var asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc)?.pointee,
              let srcFormat = AVAudioFormat(streamDescription: &asbd) else { return nil }

        var blockBuffer: CMBlockBuffer?
        var bufferList = AudioBufferList()
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sb, bufferListSizeNeededOut: nil, bufferListOut: &bufferList,
            bufferListSize: MemoryLayout<AudioBufferList>.size,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0, blockBufferOut: &blockBuffer)
        guard status == noErr else { return nil }

        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sb))
        guard frameCount > 0,
              let srcBuffer = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: frameCount) else { return nil }
        srcBuffer.frameLength = frameCount
        let abl = UnsafeMutableAudioBufferListPointer(srcBuffer.mutableAudioBufferList)
        let srcABL = UnsafeMutableAudioBufferListPointer(&bufferList)
        for i in 0..<min(abl.count, srcABL.count) {
            if let dst = abl[i].mData, let src = srcABL[i].mData {
                memcpy(dst, src, Int(srcABL[i].mDataByteSize))
                abl[i].mDataByteSize = srcABL[i].mDataByteSize
            }
        }

        if converter == nil || sourceFormat != srcFormat {
            converter = AVAudioConverter(from: srcFormat, to: targetFormat)
            sourceFormat = srcFormat
        }
        guard let converter else { return nil }
        let ratio = targetFormat.sampleRate / srcFormat.sampleRate
        let outCapacity = AVAudioFrameCount(Double(frameCount) * ratio) + 1024
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { return nil }
        var error: NSError?
        var consumed = false
        converter.convert(to: outBuffer, error: &error) { _, outStatus in
            if consumed { outStatus.pointee = .noDataNow; return nil }
            consumed = true
            outStatus.pointee = .haveData
            return srcBuffer
        }
        guard error == nil, outBuffer.frameLength > 0,
              let channelData = outBuffer.int16ChannelData else { return nil }
        return Data(bytes: channelData[0], count: Int(outBuffer.frameLength) * 2)
    }
}
