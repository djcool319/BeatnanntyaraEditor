import Foundation
import AVFoundation

// ノーツ音の差し替え (SETTING の「ノーツ音」)。PC 版の設定タブの「ノーツ音」と同じ 4 つ。
//   ・選んだファイルは、アプリの中 (Application Support/BeatrixSE/タップ.拡張子 など) にコピーして使う
//     (元のファイルを消したり動かしたりしても鳴る)
//   ・読めない形式のファイルは、コピーせずに知らせる。あとで読めなくなったときは、元の音で鳴らす
//   ・長すぎる音は 60 秒で切る (ホールド中の音はくり返すので、長い音でもよい)

enum CustomSE {
    enum Slot: String, CaseIterable, Identifiable {
        case tap, wipe, red, hold
        var id: String { rawValue }
        var label: String {
            switch self {
            case .tap: return "タップ"
            case .wipe: return "ワイプ"
            case .red: return "赤"
            case .hold: return "ホールド中"
            }
        }
    }

    private static let maxSeconds = 60.0

    static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("BeatrixSE", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 差し替えた音のファイル (無ければ nil)
    static func file(_ slot: Slot) -> URL? {
        let list = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return list.first { $0.deletingPathExtension().lastPathComponent == slot.rawValue && $0.pathExtension != "part" }
    }

    /// 選んだときのファイル名 (表示用)
    static func displayName(_ slot: Slot) -> String? {
        guard file(slot) != nil else { return nil }
        return UserDefaults.standard.string(forKey: "bx.se.\(slot.rawValue).name") ?? "(差し替えた音)"
    }

    /// ファイルを読めるか確かめてから、アプリの中にコピーして使う。読めなければ理由を返す (nil = できた)
    ///   そのまま読めない形式 (古い iOS の ogg など) は、曲と同じく WebKit で wav に直してから使う
    @MainActor
    static func set(_ slot: Slot, from src: URL) async -> String? {
        let scoped = src.startAccessingSecurityScopedResource()
        defer { if scoped { src.stopAccessingSecurityScopedResource() } }
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2) else { return "音の形式を作れません" }
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("se-import", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        var use = src
        if read(src, format: fmt) == nil {
            guard let data = try? Data(contentsOf: src) else { return "ファイルを読めませんでした" }
            let wav = tmpDir.appendingPathComponent(UUID().uuidString + ".wav")
            do {
                try await WebAudioDecoder().decode(data: data, dest: wav)
            } catch {
                return "この音のファイルは読めませんでした (wav / mp3 / ogg / m4a などにしてください)"
            }
            guard read(wav, format: fmt) != nil else {
                return "この音のファイルは読めませんでした (wav / mp3 / ogg / m4a などにしてください)"
            }
            use = wav
        }
        defer { if use != src { try? FileManager.default.removeItem(at: use) } }
        let ext = use.pathExtension.isEmpty ? "wav" : use.pathExtension.lowercased()
        let dst = folder.appendingPathComponent(slot.rawValue + "." + ext)
        let tmp = folder.appendingPathComponent(slot.rawValue + "-" + UUID().uuidString + ".part")
        do {
            try FileManager.default.copyItem(at: use, to: tmp)
        } catch {
            return "コピーできませんでした: \(error.localizedDescription)"
        }
        if let old = file(slot) { try? FileManager.default.removeItem(at: old) }
        do {
            try FileManager.default.moveItem(at: tmp, to: dst)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            return "保存できませんでした: \(error.localizedDescription)"
        }
        UserDefaults.standard.set(src.lastPathComponent, forKey: "bx.se.\(slot.rawValue).name")
        return nil
    }

    /// 元の音に戻す
    static func reset(_ slot: Slot) {
        if let f = file(slot) { try? FileManager.default.removeItem(at: f) }
        UserDefaults.standard.removeObject(forKey: "bx.se.\(slot.rawValue).name")
    }

    /// 差し替えた音を、再生用のバッファ (format: 44.1kHz・ステレオ) にする。無い / 読めないときは nil
    static func load(_ slot: Slot, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let f = file(slot) else { return nil }
        return read(f, format: format)
    }

    /// 音のファイルを読んで、format (ステレオ) に直す。モノラルは左右に同じ音
    static func read(_ url: URL, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let src = file.processingFormat
        let total = min(file.length, AVAudioFramePosition(src.sampleRate * maxSeconds))
        guard total > 0,
              let inBuf = AVAudioPCMBuffer(pcmFormat: src, frameCapacity: AVAudioFrameCount(total)) else { return nil }
        do { try file.read(into: inBuf, frameCount: AVAudioFrameCount(total)) } catch { return nil }
        // サンプリング周波数だけ合わせる (チャンネル数はそのまま)
        let chs = max(1, min(Int(src.channelCount), 2))
        guard let mid = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate,
                                      channels: AVAudioChannelCount(chs), interleaved: false),
              let conv = AVAudioConverter(from: src, to: mid) else { return nil }
        if src.channelCount > 2 { conv.channelMap = [0, 1] }
        let outCap = AVAudioFrameCount(Double(inBuf.frameLength) * format.sampleRate / src.sampleRate) + 4096
        guard let midBuf = AVAudioPCMBuffer(pcmFormat: mid, frameCapacity: outCap) else { return nil }
        var fed = false
        var err: NSError?
        let status = conv.convert(to: midBuf, error: &err) { _, outStatus in
            if fed { outStatus.pointee = .endOfStream; return nil }
            fed = true
            outStatus.pointee = .haveData
            return inBuf
        }
        guard status != .error, err == nil, midBuf.frameLength > 0,
              let mc = midBuf.floatChannelData else { return nil }
        let n = midBuf.frameLength
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n),
              let oc = out.floatChannelData else { return nil }
        out.frameLength = n
        let l = mc[0]
        let r = chs >= 2 ? mc[1] : mc[0]
        for i in 0..<Int(n) {
            oc[0][i] = l[i]
            oc[1][i] = r[i]
        }
        return out
    }
}
