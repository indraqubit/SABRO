// SABRO — Sample/Audio Browser: list, audition, tag and drag audio files from one folder (top level only) into a DAW.
import AppKit
import AVFoundation
import AudioToolbox

struct Track {
    let url: URL
    let name: String
    let modified: Date
    let size: Int64
    var duration: Double?
    var tags: [String] = []
    var ext: String { url.pathExtension.lowercased() }
}

enum AudioType {
    // Toggle label -> extensions it covers. All of these play through CoreAudio (no OGG support there).
    static let groups: [(label: String, exts: [String])] = [
        ("MP3", ["mp3"]), ("WAV", ["wav"]), ("AIFF", ["aif", "aiff"]), ("FLAC", ["flac"]), ("M4A", ["m4a", "aac"])]
    static let allExtensions = Set(groups.flatMap { $0.exts })
}

enum TagStyle {
    // Finder's standard colour tags; keys 1–7 toggle them, 0 clears.
    static let standard = ["Red", "Orange", "Yellow", "Green", "Blue", "Purple", "Gray"]
    static let colors: [String: NSColor] = [
        "Red": .systemRed, "Orange": .systemOrange, "Yellow": .systemYellow, "Green": .systemGreen,
        "Blue": .systemBlue, "Purple": .systemPurple, "Gray": .systemGray]

    static func dotted(_ tag: String) -> NSAttributedString {
        let out = NSMutableAttributedString(string: "● ", attributes: [
            .foregroundColor: colors[tag] ?? NSColor.secondaryLabelColor, .font: NSFont.systemFont(ofSize: 12)])
        out.append(NSAttributedString(string: tag, attributes: [
            .foregroundColor: NSColor.labelColor, .font: NSFont.systemFont(ofSize: 12)]))
        return out
    }
}

enum AudioInfo {
    static func duration(of url: URL) -> Double? {
        var fileID: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &fileID) == noErr, let f = fileID else { return nil }
        defer { AudioFileClose(f) }
        var seconds: Double = 0
        var size = UInt32(MemoryLayout<Double>.size)
        guard AudioFileGetProperty(f, kAudioFilePropertyEstimatedDuration, &size, &seconds) == noErr else { return nil }
        return seconds
    }
}

func formatTime(_ s: Double?) -> String {
    guard let s = s, s.isFinite, s >= 0 else { return "–" }
    let t = Int(s.rounded())
    return String(format: "%d:%02d", t / 60, t % 60)
}

enum Waveform {
    // Peak per bin, max |sample| across channels. Decodes the whole file once.
    static func peaks(of url: URL, bins: Int = 1200, isCancelled: () -> Bool = { false }) -> [Float]? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let total = file.length
        guard total > 0 else { return nil }
        let format = file.processingFormat
        let chunk: AVAudioFrameCount = 65536
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { return nil }
        var out = [Float](repeating: 0, count: bins)
        var frameIndex: Int64 = 0
        let channels = Int(format.channelCount)
        while frameIndex < total {
            if isCancelled() { return nil }
            do { try file.read(into: buf, frameCount: chunk) } catch { break }
            let n = Int(buf.frameLength)
            if n == 0 { break }
            guard let data = buf.floatChannelData else { return nil }
            for c in 0..<channels {
                let ch = data[c]
                for i in 0..<n {
                    let bin = Int((frameIndex + Int64(i)) * Int64(bins) / total)
                    let v = abs(ch[i])
                    if bin < bins && v > out[bin] { out[bin] = v }
                }
            }
            frameIndex += Int64(n)
        }
        return out
    }
}

enum FolderScanner {
    struct Failure: Error {
        let message: String
        let isPermission: Bool
    }
    static let recursiveLimit = 20000
    static let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .tagNamesKey]

    static func scan(folder: URL, recursive: Bool, durations: [String: Double]) -> Result<[Track], Failure> {
        let fm = FileManager.default
        var urls: [URL]
        do {
            // Reading the top level first also surfaces a permission error in recursive mode.
            urls = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys,
                                              options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants, .skipsPackageDescendants])
        } catch {
            return .failure(describe(error))
        }
        if recursive {
            urls = []
            if let en = fm.enumerator(at: folder, includingPropertiesForKeys: keys,
                                      options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
                for case let u as URL in en where AudioType.allExtensions.contains(u.pathExtension.lowercased()) {
                    urls.append(u)
                    if urls.count >= recursiveLimit { break }
                }
            }
        }
        let prefix = folder.standardizedFileURL.path + "/"
        var result: [Track] = []
        for u in urls where AudioType.allExtensions.contains(u.pathExtension.lowercased()) {
            guard let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
            var name = u.deletingPathExtension().lastPathComponent
            if recursive {
                let rel = u.deletingPathExtension().standardizedFileURL.path
                if rel.hasPrefix(prefix) { name = String(rel.dropFirst(prefix.count)) }
            }
            result.append(Track(url: u, name: name,
                                modified: v.contentModificationDate ?? .distantPast,
                                size: Int64(v.fileSize ?? 0), duration: durations[u.path],
                                tags: v.tagNames ?? []))
        }
        return .success(result)
    }

    static func describe(_ error: Error) -> Failure {
        func isPerm(_ e: NSError) -> Bool {
            (e.domain == NSCocoaErrorDomain && e.code == NSFileReadNoPermissionError)
                || (e.domain == NSPOSIXErrorDomain && (e.code == Int(EPERM) || e.code == Int(EACCES)))
        }
        let ns = error as NSError
        let perm = isPerm(ns) || ((ns.userInfo[NSUnderlyingErrorKey] as? NSError).map(isPerm) ?? false)
        return Failure(message: perm ? "No access to this folder" : ns.localizedDescription, isPermission: perm)
    }
}

/// Set from the main thread, read by a background job between chunks.
final class CancelFlag {
    var cancelled = false
}

/// One FSEvents stream for the whole folder tree (no per-folder file descriptors).
/// Reports file-level events with their flags, coalesced over `latency` seconds.
final class FolderWatcher {
    typealias Handler = ([(path: String, flags: UInt32)]) -> Void
    private var stream: FSEventStreamRef?
    fileprivate let handler: Handler

    init(path: String, latency: Double = 0.5, handler: @escaping Handler) {
        self.handler = handler
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info = info else { return }
            let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self)
            var events: [(path: String, flags: UInt32)] = []
            for i in 0..<count {
                if let p = list[i] as? String { events.append((path: p, flags: flags[i])) }
            }
            watcher.handler(events)
        }
        let createFlags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents)
        guard let s = FSEventStreamCreate(kCFAllocatorDefault, callback, &ctx, [path] as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, createFlags) else { return }
        FSEventStreamSetDispatchQueue(s, DispatchQueue.main)
        FSEventStreamStart(s)
        stream = s
    }

    func stop() {
        guard let s = stream else { return }
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
        stream = nil
    }

    deinit { stop() }
}

final class WaveformView: NSView {
    var peaks: [Float] = [] { didSet { needsDisplay = true } }
    var progress: Double = 0 { didSet { if abs(progress - oldValue) > 0.0003 { needsDisplay = true } } }
    var isLoading = false { didSet { needsDisplay = true } }
    var onSeek: ((Double) -> Void)?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        NSColor.controlBackgroundColor.setFill()
        NSBezierPath(roundedRect: b, xRadius: 6, yRadius: 6).fill()
        let w = Int(b.width)
        guard !peaks.isEmpty, w > 0 else {
            let text = (isLoading ? "Reading waveform…" : "Click a file to play") as NSString
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11),
                                                        .foregroundColor: NSColor.secondaryLabelColor]
            let size = text.size(withAttributes: attrs)
            text.draw(at: NSPoint(x: b.midX - size.width / 2, y: b.midY - size.height / 2), withAttributes: attrs)
            return
        }
        let mid = b.midY
        let half = b.height / 2 - 4
        let playedX = CGFloat(progress) * b.width
        let played = NSBezierPath()
        let rest = NSBezierPath()
        let n = peaks.count
        for x in 0..<w {
            let i0 = x * n / w
            let i1 = min(max(i0 + 1, (x + 1) * n / w), n)
            var m: Float = 0
            for i in i0..<i1 { m = max(m, peaks[i]) }
            let h = max(0.5, CGFloat(min(m, 1)) * half)
            let r = NSRect(x: CGFloat(x), y: mid - h, width: 1, height: h * 2)
            if CGFloat(x) < playedX { played.appendRect(r) } else { rest.appendRect(r) }
        }
        NSColor.controlAccentColor.setFill()
        played.fill()
        NSColor.secondaryLabelColor.withAlphaComponent(0.55).setFill()
        rest.fill()
        NSColor.labelColor.setFill()
        NSRect(x: playedX - 0.5, y: 0, width: 1, height: b.height).fill()
    }

    override func mouseDown(with event: NSEvent) { seek(event) }
    override func mouseDragged(with event: NSEvent) { seek(event) }
    private func seek(_ event: NSEvent) {
        guard bounds.width > 0 else { return }
        let p = convert(event.locationInWindow, from: nil)
        onSeek?(Double(min(max(p.x / bounds.width, 0), 1)))
    }
}

final class TrackTable: NSTableView {
    var onSpace: (() -> Void)?
    var onReturn: (() -> Void)?
    var onNudge: ((Double) -> Void)?
    var onChar: ((String) -> Bool)?
    var onTrash: (() -> Void)?
    var onVolume: ((Double) -> Void)?
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 49: onSpace?()
        case 36, 76: onReturn?()
        case 51 where event.modifierFlags.contains(.command): onTrash?()
        case 126 where event.modifierFlags.contains(.command): onVolume?(1)
        case 125 where event.modifierFlags.contains(.command): onVolume?(-1)
        case 123: onNudge?(-5)
        case 124: onNudge?(5)
        default:
            let mods = event.modifierFlags.intersection([.command, .option, .control])
            if mods.isEmpty, let c = event.charactersIgnoringModifiers, onChar?(c) == true { return }
            super.keyDown(with: event)
        }
    }
}

final class MainController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    private var folder: URL
    private var all: [Track] = []
    private var shown: [Track] = []
    private var durationCache: [String: Double] = [:]
    private var suppressAutoplay = false

    private let table = TrackTable()
    private let searchField = NSSearchField()
    private let typeControl = NSSegmentedControl(labels: AudioType.groups.map { $0.label },
                                                 trackingMode: .selectAny, target: nil, action: nil)
    private let folderLabel = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let subfolderToggle = NSButton(checkboxWithTitle: "Subfolders", target: nil, action: nil)
    private let privacyButton = NSButton(title: "Open Privacy Settings…", target: nil, action: nil)
    private var scanError: FolderScanner.Failure?
    private var scanToken = 0
    private let playButton = NSButton(title: "▶", target: nil, action: nil)
    private let nowLabel = NSTextField(labelWithString: "Nothing playing")
    private let waveform = WaveformView()
    private var peakCache: [String: [Float]] = [:]
    private var waveformToken = 0
    private let timeLabel = NSTextField(labelWithString: "0:00 / 0:00")
    // Master volume in dB; the bottom of the fader (-40) is mute. AVAudioPlayer can't boost above 0 dB.
    private static let volumeFloorDB = -40.0
    private let volumeSlider = NSSlider(value: 0, minValue: -40, maxValue: 0, target: nil, action: nil)
    private let volumeLabel = NSTextField(labelWithString: "0.0 dB")

    private var player: AVAudioPlayer?
    private var playingURL: URL?
    private var timer: Timer?
    private var watcher: FolderWatcher?
    private var waveformCancel: CancelFlag?
    private let waveformQueue = DispatchQueue(label: "sabro.waveform", qos: .userInitiated)
    private let durationQueue = DispatchQueue(label: "sabro.durations", qos: .utility)
    private var durationFailed = Set<String>()
    private var durationLoading = false
    private static let peakCacheLimit = 300
    private var rescanWork: DispatchWorkItem?

    private let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    init() {
        if let saved = UserDefaults.standard.string(forKey: "folder") {
            folder = URL(fileURLWithPath: saved, isDirectory: true)
        } else {
            folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        }
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: - Layout

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 880, height: 600))

        let chooseButton = NSButton(title: "Folder…", target: self, action: #selector(chooseFolder(_:)))
        let refreshButton = NSButton(title: "Refresh", target: self, action: #selector(refresh(_:)))
        folderLabel.lineBreakMode = .byTruncatingHead
        folderLabel.textColor = .secondaryLabelColor
        folderLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        folderLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        countLabel.textColor = .secondaryLabelColor
        countLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        searchField.placeholderString = "Filter (⌘F)"
        searchField.sendsSearchStringImmediately = true
        searchField.target = self
        searchField.action = #selector(searchChanged(_:))
        searchField.widthAnchor.constraint(equalToConstant: 220).isActive = true

        let savedTypes = UserDefaults.standard.stringArray(forKey: "types") ?? ["MP3"]
        for (i, g) in AudioType.groups.enumerated() { typeControl.setSelected(savedTypes.contains(g.label), forSegment: i) }
        typeControl.target = self
        typeControl.action = #selector(typeChanged(_:))
        typeControl.toolTip = "File types to list (pick any combination)"

        subfolderToggle.target = self
        subfolderToggle.action = #selector(subfoldersChanged(_:))
        subfolderToggle.state = UserDefaults.standard.bool(forKey: "recursive") ? .on : .off
        subfolderToggle.toolTip = "Also list files inside subfolders (for sample packs)"
        privacyButton.target = self
        privacyButton.action = #selector(openPrivacySettings(_:))
        privacyButton.isHidden = true

        let top = NSStackView(views: [chooseButton, refreshButton, typeControl, subfolderToggle,
                                      folderLabel, countLabel, privacyButton, searchField])
        top.orientation = .horizontal
        top.spacing = 8

        // Table
        let columns: [(String, String, CGFloat, Bool)] = [
            ("name", "Name", 320, true), ("type", "Type", 50, true), ("tags", "Tags", 130, true), ("duration", "Length", 70, false),
            ("modified", "Downloaded", 140, false), ("size", "Size", 80, false)]
        for (id, title, width, asc) in columns {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title
            c.width = width
            c.minWidth = 50
            c.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: asc)
            table.addTableColumn(c)
        }
        table.style = .fullWidth
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(doubleClicked(_:))
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.onSpace = { [weak self] in self?.togglePlay(nil) }
        table.onReturn = { [weak self] in self?.playSelected() }
        table.onNudge = { [weak self] secs in self?.nudge(secs) }
        table.onVolume = { [weak self] step in self?.stepVolume(step) }
        table.onChar = { [weak self] c in self?.handleChar(c) ?? false }
        table.onTrash = { [weak self] in
            guard let self = self else { return }
            self.trash(rows: Array(self.table.selectedRowIndexes))
        }

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        table.menu = menu

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder

        // Transport
        playButton.target = self
        playButton.action = #selector(togglePlay(_:))
        playButton.bezelStyle = .rounded
        playButton.widthAnchor.constraint(equalToConstant: 44).isActive = true
        nowLabel.lineBreakMode = .byTruncatingMiddle
        nowLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        nowLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        waveform.onSeek = { [weak self] f in self?.seek(toFraction: f) }
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        timeLabel.alignment = .right
        timeLabel.widthAnchor.constraint(equalToConstant: 100).isActive = true
        let speaker = NSTextField(labelWithString: "Vol")
        speaker.textColor = .secondaryLabelColor
        volumeSlider.target = self
        volumeSlider.action = #selector(volumeChanged(_:))
        volumeSlider.isContinuous = true
        volumeSlider.toolTip = "Master volume (⌘↑ / ⌘↓ = ±1 dB, double-click the value for 0 dB)"
        volumeSlider.widthAnchor.constraint(equalToConstant: 130).isActive = true
        volumeSlider.doubleValue = UserDefaults.standard.object(forKey: "volumeDB") as? Double ?? 0
        volumeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        volumeLabel.alignment = .right
        volumeLabel.widthAnchor.constraint(equalToConstant: 58).isActive = true
        let resetClick = NSClickGestureRecognizer(target: self, action: #selector(resetVolume(_:)))
        resetClick.numberOfClicksRequired = 2
        volumeLabel.addGestureRecognizer(resetClick)
        updateVolumeLabel()

        let bottom = NSStackView(views: [playButton, nowLabel, timeLabel, speaker, volumeSlider, volumeLabel])
        bottom.orientation = .horizontal
        bottom.spacing = 10

        for v in [top, scroll, waveform, bottom] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            top.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            top.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: waveform.topAnchor, constant: -8),
            waveform.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            waveform.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            waveform.heightAnchor.constraint(equalToConstant: 90),
            waveform.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -6),
            bottom.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            bottom.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            bottom.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),
            bottom.heightAnchor.constraint(equalToConstant: 28),
        ])
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        table.sortDescriptors = [NSSortDescriptor(key: "modified", ascending: false)]
        scan()
        watchFolder()
        NotificationCenter.default.addObserver(self, selector: #selector(appActivated(_:)),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
        timer = Timer.scheduledTimer(timeInterval: 0.1, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
    }

    // MARK: - Scanning

    private func scan() {
        folderLabel.stringValue = folder.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
        scanToken += 1
        let token = scanToken
        let folder = self.folder
        let recursive = subfolderToggle.state == .on
        let durations = durationCache
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = FolderScanner.scan(folder: folder, recursive: recursive, durations: durations)
            DispatchQueue.main.async { [weak self] in
                guard let self = self, token == self.scanToken else { return }
                switch result {
                case .success(let tracks):
                    self.scanError = nil
                    self.all = tracks
                case .failure(let failure):
                    self.scanError = failure
                    self.all = []
                }
                self.privacyButton.isHidden = !(self.scanError?.isPermission ?? false)
                self.applyFilterAndSort()
                self.loadMissingDurations()
            }
        }
    }

    private func loadMissingDurations() {
        guard !durationLoading else { return }  // the running job re-checks when it finishes
        let missing = all.filter { $0.duration == nil && !durationFailed.contains($0.url.path) }.map { $0.url }
        guard !missing.isEmpty else { return }
        durationLoading = true
        durationQueue.async { [weak self] in
            var found: [String: Double] = [:]
            var failed: [String] = []
            for (i, u) in missing.enumerated() {
                if let d = AudioInfo.duration(of: u) { found[u.path] = d } else { failed.append(u.path) }
                let last = i == missing.count - 1
                if last || found.count + failed.count >= 300 {
                    let batch = found, bad = failed
                    found = [:]
                    failed = []
                    DispatchQueue.main.async { [weak self] in self?.applyDurations(batch, failed: bad, done: last) }
                }
            }
        }
    }

    private func applyDurations(_ found: [String: Double], failed: [String], done: Bool) {
        durationCache.merge(found) { _, new in new }
        durationFailed.formUnion(failed)
        for i in all.indices where all[i].duration == nil { all[i].duration = durationCache[all[i].url.path] }
        for i in shown.indices where shown[i].duration == nil { shown[i].duration = durationCache[shown[i].url.path] }
        if done {
            durationLoading = false
            loadMissingDurations()  // files that arrived while this job ran
        }
        if table.sortDescriptors.first?.key == "duration" {
            if done { applyFilterAndSort() }
        } else {
            let col = table.column(withIdentifier: NSUserInterfaceItemIdentifier("duration"))
            if col >= 0 && !shown.isEmpty {
                table.reloadData(forRowIndexes: IndexSet(integersIn: 0..<shown.count), columnIndexes: IndexSet(integer: col))
            }
        }
    }

    private func watchFolder() {
        watcher?.stop()
        let root = folder.standardizedFileURL.path
        let changeMask = UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved
                                | kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemModified)
        let rescanMask = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged)
        watcher = FolderWatcher(path: root) { [weak self] events in
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                let recursive = self.subfolderToggle.state == .on
                let relevant = events.contains { e in
                    if e.flags & rescanMask != 0 { return true }
                    guard e.flags & changeMask != 0 else { return false }  // e.g. xattr/tag-only changes
                    let u = URL(fileURLWithPath: e.path)
                    let ext = u.pathExtension.lowercased()
                    let isDir = e.flags & UInt32(kFSEventStreamEventFlagItemIsDir) != 0
                    if isDir { return recursive }
                    guard AudioType.allExtensions.contains(ext) else { return false }
                    return recursive || u.deletingLastPathComponent().standardizedFileURL.path == root
                }
                if relevant { self.scheduleRescan() }
            }
        }
    }

    private func scheduleRescan() {
        rescanWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.scan() }
        rescanWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: work)
    }

    private func less(_ a: Track, _ b: Track, key: String) -> Bool {
        switch key {
        case "name": return a.name.localizedStandardCompare(b.name) == .orderedAscending
        case "duration": return (a.duration ?? 0) < (b.duration ?? 0)
        case "size": return a.size < b.size
        case "type": return a.ext < b.ext
        case "tags": return a.tags.joined(separator: ",").localizedStandardCompare(b.tags.joined(separator: ",")) == .orderedAscending
        default: return a.modified < b.modified
        }
    }

    private func applyFilterAndSort() {
        let selected = Set(table.selectedRowIndexes.compactMap { $0 < shown.count ? shown[$0].url : nil })
        let q = searchField.stringValue.trimmingCharacters(in: .whitespaces)
        let enabled = enabledExtensions
        let typed = all.filter { enabled.contains($0.ext) }
        var list = q.isEmpty ? typed : typed.filter { t in t.name.localizedCaseInsensitiveContains(q) || t.tags.contains { $0.localizedCaseInsensitiveContains(q) } }
        let sd = table.sortDescriptors.first
        let key = sd?.key ?? "modified"
        let asc = sd?.ascending ?? false
        list.sort { asc ? less($0, $1, key: key) : less($1, $0, key: key) }
        shown = list

        suppressAutoplay = true
        table.reloadData()
        var idx = IndexSet()
        for (i, t) in shown.enumerated() where selected.contains(t.url) { idx.insert(i) }
        table.selectRowIndexes(idx, byExtendingSelection: false)
        suppressAutoplay = false

        if let err = scanError {
            countLabel.stringValue = err.message
            countLabel.textColor = .systemRed
            countLabel.toolTip = err.isPermission
                ? "macOS blocked SABRO from reading this folder. Allow it in Privacy & Security → Files and Folders (or Full Disk Access), then press Refresh."
                : err.message
            return
        }
        countLabel.textColor = .secondaryLabelColor
        var text = q.isEmpty ? "\(typed.count) files" : "\(shown.count) / \(typed.count)"
        var hidden: [String] = []
        for (i, g) in AudioType.groups.enumerated() where !typeControl.isSelected(forSegment: i) {
            let n = all.filter { g.exts.contains($0.ext) }.count
            if n > 0 { hidden.append("\(n) \(g.label)") }
        }
        if !hidden.isEmpty { text += " · " + hidden.joined(separator: ", ") + " hidden" }
        if all.count >= FolderScanner.recursiveLimit { text += " · first \(FolderScanner.recursiveLimit)" }
        countLabel.stringValue = text
        countLabel.toolTip = hidden.isEmpty ? nil : "Turn on the matching type buttons to list these files."
    }

    // MARK: - Table data / drag

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let col = tableColumn, row < shown.count else { return nil }
        let id = col.identifier
        let cell: NSTableCellView
        if let reused = tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView {
            cell = reused
        } else {
            cell = NSTableCellView()
            cell.identifier = id
            let tf = NSTextField(labelWithString: "")
            tf.translatesAutoresizingMaskIntoConstraints = false
            tf.lineBreakMode = .byTruncatingMiddle
            cell.addSubview(tf)
            cell.textField = tf
            NSLayoutConstraint.activate([
                tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
        }
        let t = shown[row]
        let tf = cell.textField!
        tf.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        tf.alignment = .left
        switch id.rawValue {
        case "name":
            let playing = (t.url == playingURL)
            tf.stringValue = playing ? "▶︎ " + t.name : t.name
            tf.font = .systemFont(ofSize: 12, weight: playing ? .semibold : .regular)
        case "type":
            tf.stringValue = t.ext.uppercased()
        case "tags":
            let out = NSMutableAttributedString()
            for (i, tag) in t.tags.enumerated() {
                if i > 0 { out.append(NSAttributedString(string: "  ")) }
                out.append(TagStyle.dotted(tag))
            }
            tf.attributedStringValue = out
        case "duration":
            tf.stringValue = formatTime(t.duration)
            tf.alignment = .right
        case "modified":
            tf.stringValue = dateFormatter.string(from: t.modified)
        default:
            tf.stringValue = ByteCountFormatter.string(fromByteCount: t.size, countStyle: .file)
            tf.alignment = .right
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        applyFilterAndSort()
    }

    // Each dragged row is put on the pasteboard as a file URL, same as a Finder drag.
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard row < shown.count else { return nil }
        return shown[row].url as NSURL
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !suppressAutoplay, table.selectedRowIndexes.count == 1 else { return }
        playSelected()
    }

    // MARK: - Playback

    private func play(_ t: Track) {
        do {
            let p = try AVAudioPlayer(contentsOf: t.url)
            player?.stop()
            player = p
            p.volume = currentGain
            p.prepareToPlay()
            p.play()
            playingURL = t.url
            nowLabel.stringValue = t.name
            waveform.progress = 0
            loadWaveform(for: t.url)
            refreshNameColumn()
            tick()
        } catch {
            NSSound.beep()
            nowLabel.stringValue = "Can't play: \(t.name)"
        }
    }

    private func playSelected() {
        guard let row = table.selectedRowIndexes.first, row < shown.count else { return }
        play(shown[row])
    }

    private func refreshNameColumn() {
        guard !shown.isEmpty else { return }
        table.reloadData(forRowIndexes: IndexSet(integersIn: 0..<shown.count), columnIndexes: IndexSet(integer: 0))
    }

    @objc func togglePlay(_ sender: Any?) {
        guard let p = player else { playSelected(); return }
        if p.isPlaying { p.pause() } else { p.play() }
        tick()
    }

    @objc private func tick() {
        guard let p = player else { return }
        waveform.progress = p.duration > 0 ? p.currentTime / p.duration : 0
        timeLabel.stringValue = "\(formatTime(p.currentTime)) / \(formatTime(p.duration))"
        let title = p.isPlaying ? "❚❚" : "▶"
        if playButton.title != title { playButton.title = title }
    }

    private var currentGain: Float {
        let db = volumeSlider.doubleValue
        return db <= Self.volumeFloorDB ? 0 : Float(pow(10, db / 20))
    }

    private func updateVolumeLabel() {
        let db = volumeSlider.doubleValue
        volumeLabel.stringValue = db <= Self.volumeFloorDB ? "−∞ dB" : String(format: "%.1f dB", db)
    }

    @objc private func volumeChanged(_ sender: Any?) {
        player?.volume = currentGain
        UserDefaults.standard.set(volumeSlider.doubleValue, forKey: "volumeDB")
        updateVolumeLabel()
    }

    private func stepVolume(_ db: Double) {
        volumeSlider.doubleValue = min(max(volumeSlider.doubleValue + db, Self.volumeFloorDB), 0)
        volumeChanged(nil)
    }

    @objc private func resetVolume(_ sender: Any?) {
        volumeSlider.doubleValue = 0
        volumeChanged(nil)
    }

    private func seek(toFraction f: Double) {
        guard let p = player else { return }
        p.currentTime = f * p.duration
        tick()
    }

    private func nudge(_ seconds: Double) {
        guard let p = player else { return }
        p.currentTime = min(max(p.currentTime + seconds, 0), p.duration)
        tick()
    }

    private func loadWaveform(for url: URL) {
        waveformToken += 1
        waveformCancel?.cancelled = true
        if let cached = peakCache[url.path] {
            waveform.isLoading = false
            waveform.peaks = cached
            return
        }
        let token = waveformToken
        let flag = CancelFlag()
        waveformCancel = flag
        waveform.peaks = []
        waveform.isLoading = true
        waveformQueue.async { [weak self] in
            if flag.cancelled { return }
            let p = Waveform.peaks(of: url, isCancelled: { flag.cancelled }) ?? []
            if flag.cancelled { return }
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                if !p.isEmpty {
                    if self.peakCache.count >= Self.peakCacheLimit { self.peakCache.removeAll(keepingCapacity: true) }
                    self.peakCache[url.path] = p
                }
                guard token == self.waveformToken else { return }
                self.waveform.isLoading = false
                self.waveform.peaks = p
            }
        }
    }

    @objc private func doubleClicked(_ sender: Any?) {
        let row = table.clickedRow
        if row >= 0 && row < shown.count { play(shown[row]) }
    }

    // MARK: - Actions

    private func targetRows() -> [Int] {
        let clicked = table.clickedRow
        if clicked >= 0 && !table.selectedRowIndexes.contains(clicked) { return [clicked] }
        return Array(table.selectedRowIndexes)
    }

    @objc private func playClicked(_ sender: Any?) {
        if let r = targetRows().first, r < shown.count { play(shown[r]) }
    }

    @objc private func revealInFinder(_ sender: Any?) {
        let urls = targetRows().filter { $0 < shown.count }.map { shown[$0].url }
        if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    }

    @objc private func copyPath(_ sender: Any?) {
        let paths = targetRows().filter { $0 < shown.count }.map { shown[$0].url.path }
        guard !paths.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
    }

    // MARK: - Trash / move / copy

    private enum Transfer { case move, copy }

    private var recentDestinations: [URL] {
        let paths = UserDefaults.standard.stringArray(forKey: "recentDestinations") ?? []
        var isDir: ObjCBool = false
        return paths.filter { FileManager.default.fileExists(atPath: $0, isDirectory: &isDir) && isDir.boolValue }
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    private func rememberDestination(_ dir: URL) {
        var paths = recentDestinations.map { $0.path }.filter { $0 != dir.path }
        paths.insert(dir.path, at: 0)
        UserDefaults.standard.set(Array(paths.prefix(6)), forKey: "recentDestinations")
    }

    private func transferMenu(_ title: String, recent: Selector, choose: Selector, enabled: Bool) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        parent.isEnabled = enabled
        let sub = NSMenu(title: title)
        sub.autoenablesItems = false
        for dir in recentDestinations {
            let item = NSMenuItem(title: dir.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"),
                                  action: recent, keyEquivalent: "")
            item.representedObject = dir
            item.target = self
            sub.addItem(item)
        }
        if !sub.items.isEmpty { sub.addItem(.separator()) }
        let chooseItem = NSMenuItem(title: "Choose Folder…", action: choose, keyEquivalent: "")
        chooseItem.target = self
        sub.addItem(chooseItem)
        parent.submenu = sub
        return parent
    }

    @objc private func trashMenuItem(_ sender: Any?) { trash(rows: targetRows()) }
    @objc private func moveToRecent(_ sender: NSMenuItem) {
        if let dir = sender.representedObject as? URL { transfer(.move, rows: targetRows(), to: dir) }
    }
    @objc private func copyToRecent(_ sender: NSMenuItem) {
        if let dir = sender.representedObject as? URL { transfer(.copy, rows: targetRows(), to: dir) }
    }
    @objc private func moveToChosen(_ sender: Any?) { chooseDestination(.move, rows: targetRows()) }
    @objc private func copyToChosen(_ sender: Any?) { chooseDestination(.copy, rows: targetRows()) }

    private func chooseDestination(_ kind: Transfer, rows: [Int]) {
        guard let window = view.window, !rows.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = kind == .move ? "Move Here" : "Copy Here"
        panel.directoryURL = recentDestinations.first ?? folder
        panel.beginSheetModal(for: window) { [weak self] resp in
            guard resp == .OK, let dir = panel.url else { return }
            self?.transfer(kind, rows: rows, to: dir)
        }
    }

    // Never overwrites: a name clash becomes "name 2.mp3", "name 3.mp3", ...
    private func uniqueDestination(for src: URL, in dir: URL) -> URL {
        let base = src.deletingPathExtension().lastPathComponent
        let ext = src.pathExtension
        var dest = dir.appendingPathComponent(src.lastPathComponent)
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = dir.appendingPathComponent("\(base) \(n)").appendingPathExtension(ext)
            n += 1
        }
        return dest
    }

    private func transfer(_ kind: Transfer, rows: [Int], to dir: URL) {
        let urls = rows.filter { $0 < shown.count }.map { shown[$0].url }
        guard !urls.isEmpty else { return }
        let fm = FileManager.default
        var errors: [String] = []
        for u in urls {
            if kind == .move && u.deletingLastPathComponent().standardizedFileURL.path == dir.standardizedFileURL.path { continue }
            let dest = uniqueDestination(for: u, in: dir)
            do {
                if kind == .move { try fm.moveItem(at: u, to: dest) } else { try fm.copyItem(at: u, to: dest) }
            } catch {
                errors.append("\(u.lastPathComponent): \(error.localizedDescription)")
            }
        }
        rememberDestination(dir)
        scan()
        showErrors(errors, title: kind == .move ? "Some files could not be moved" : "Some files could not be copied")
    }

    private func trash(rows: [Int]) {
        let urls = rows.filter { $0 < shown.count }.map { shown[$0].url }
        guard !urls.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = urls.count == 1
            ? "Move \"\(urls[0].deletingPathExtension().lastPathComponent)\" to the Trash?"
            : "Move \(urls.count) files to the Trash?"
        alert.informativeText = "You can put them back from the Trash in Finder."
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        var errors: [String] = []
        for u in urls {
            if u == playingURL { stopPlayback() }
            do { try FileManager.default.trashItem(at: u, resultingItemURL: nil) }
            catch { errors.append("\(u.lastPathComponent): \(error.localizedDescription)") }
        }
        scan()
        showErrors(errors, title: "Some files could not be moved to the Trash")
    }

    private func stopPlayback() {
        player?.stop()
        player = nil
        playingURL = nil
        nowLabel.stringValue = "Nothing playing"
        timeLabel.stringValue = "0:00 / 0:00"
        playButton.title = "▶"
        waveformToken += 1
        waveformCancel?.cancelled = true
        waveform.isLoading = false
        waveform.peaks = []
        waveform.progress = 0
    }

    private func showErrors(_ errors: [String], title: String) {
        guard !errors.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = errors.prefix(8).joined(separator: "\n") + (errors.count > 8 ? "\n…" : "")
        alert.runModal()
    }

    // MARK: - Finder tags

    private func knownTags() -> [String] {
        let extra = Set(all.flatMap { $0.tags }).subtracting(TagStyle.standard)
        return TagStyle.standard + extra.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let rows = targetRows().filter { $0 < shown.count }
        let any = !rows.isEmpty
        func add(_ title: String, _ action: Selector) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = any
        }
        add("Play", #selector(playClicked(_:)))
        add("Reveal in Finder", #selector(revealInFinder(_:)))
        add("Copy Path", #selector(copyPath(_:)))
        menu.addItem(.separator())
        add("Move to Trash", #selector(trashMenuItem(_:)))
        menu.addItem(transferMenu("Move To", recent: #selector(moveToRecent(_:)), choose: #selector(moveToChosen(_:)), enabled: any))
        menu.addItem(transferMenu("Copy To", recent: #selector(copyToRecent(_:)), choose: #selector(copyToChosen(_:)), enabled: any))
        menu.addItem(.separator())
        for tag in knownTags() {
            let item = NSMenuItem(title: tag, action: #selector(tagMenuItem(_:)), keyEquivalent: "")
            item.attributedTitle = TagStyle.dotted(tag)
            item.representedObject = tag
            item.target = self
            item.isEnabled = any
            if let i = TagStyle.standard.firstIndex(of: tag) {
                item.keyEquivalent = "\(i + 1)"
                item.keyEquivalentModifierMask = []
            }
            let count = rows.filter { shown[$0].tags.contains(tag) }.count
            item.state = count == 0 ? .off : (count == rows.count ? .on : .mixed)
            menu.addItem(item)
        }
        menu.addItem(.separator())
        add("New Tag…", #selector(newTagMenuItem(_:)))
        add("Clear Tags", #selector(clearTagsMenuItem(_:)))
    }

    private func handleChar(_ c: String) -> Bool {
        let rows = Array(table.selectedRowIndexes)
        guard !rows.isEmpty else { return false }
        if c == "0" { updateTags(rows: rows) { _ in [] }; return true }
        if let n = Int(c), n >= 1, n <= TagStyle.standard.count {
            toggleTag(TagStyle.standard[n - 1], rows: rows)
            return true
        }
        if c == "t" { askNewTag(rows: rows); return true }
        return false
    }

    @objc private func tagMenuItem(_ sender: NSMenuItem) {
        guard let tag = sender.representedObject as? String else { return }
        toggleTag(tag, rows: targetRows())
    }

    @objc private func newTagMenuItem(_ sender: Any?) { askNewTag(rows: targetRows()) }

    @objc private func clearTagsMenuItem(_ sender: Any?) { updateTags(rows: targetRows()) { _ in [] } }

    private func toggleTag(_ tag: String, rows: [Int]) {
        let valid = rows.filter { $0 < shown.count }
        guard !valid.isEmpty else { return }
        let allHave = valid.allSatisfy { shown[$0].tags.contains(tag) }
        updateTags(rows: valid) { tags in
            allHave ? tags.filter { $0 != tag } : (tags.contains(tag) ? tags : tags + [tag])
        }
    }

    private func askNewTag(rows: [Int]) {
        let valid = rows.filter { $0 < shown.count }
        guard !valid.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = valid.count == 1 ? "Add tag to \"\(shown[valid[0]].name)\"" : "Add tag to \(valid.count) files"
        alert.informativeText = "Separate several tags with commas."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let newTags = field.stringValue.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !newTags.isEmpty else { return }
        updateTags(rows: valid) { tags in tags + newTags.filter { !tags.contains($0) } }
    }

    // Writes the tags to the file itself (com.apple.metadata:_kMDItemUserTags), so Finder shows them.
    private func updateTags(rows: [Int], transform: ([String]) -> [String]) {
        let valid = rows.filter { $0 < shown.count }
        var failed = 0
        for r in valid {
            let url = shown[r].url
            let newTags = transform(shown[r].tags)
            do {
                try (url as NSURL).setResourceValue(newTags, forKey: .tagNamesKey)
                shown[r].tags = newTags
                if let i = all.firstIndex(where: { $0.url == url }) { all[i].tags = newTags }
            } catch {
                failed += 1
            }
        }
        let col = table.column(withIdentifier: NSUserInterfaceItemIdentifier("tags"))
        if col >= 0 && !valid.isEmpty {
            table.reloadData(forRowIndexes: IndexSet(valid), columnIndexes: IndexSet(integer: col))
        }
        if failed > 0 { NSSound.beep() }
    }

    // Tags edited in Finder don't touch the folder itself, so re-read when the app comes back to front.
    @objc private func appActivated(_ note: Notification) { scan() }

    @objc private func searchChanged(_ sender: Any?) { applyFilterAndSort() }

    private var enabledExtensions: Set<String> {
        var set = Set<String>()
        for (i, g) in AudioType.groups.enumerated() where typeControl.isSelected(forSegment: i) { set.formUnion(g.exts) }
        return set
    }

    @objc private func subfoldersChanged(_ sender: Any?) {
        UserDefaults.standard.set(subfolderToggle.state == .on, forKey: "recursive")
        scan()
    }

    @objc private func openPrivacySettings(_ sender: Any?) {
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles",
            "x-apple.systempreferences:com.apple.preference.security",
        ]
        for c in candidates {
            if let url = URL(string: c), NSWorkspace.shared.open(url) { return }
        }
    }

    @objc private func typeChanged(_ sender: Any?) {
        let labels = AudioType.groups.enumerated().filter { typeControl.isSelected(forSegment: $0.offset) }.map { $0.element.label }
        UserDefaults.standard.set(labels, forKey: "types")
        applyFilterAndSort()
    }

    @objc func focusSearch(_ sender: Any?) { view.window?.makeFirstResponder(searchField) }

    @objc func refresh(_ sender: Any?) { scan() }

    @objc private func chooseFolder(_ sender: Any?) {
        guard let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = folder
        panel.beginSheetModal(for: window) { [weak self] resp in
            guard resp == .OK, let url = panel.url, let self = self else { return }
            self.folder = url
            UserDefaults.standard.set(url.path, forKey: "folder")
            self.scan()
            self.watchFolder()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    var controller: MainController!

    func applicationDidFinishLaunching(_ notification: Notification) {
        controller = MainController()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 600),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "SABRO — Sample/Audio Browser"
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 880, height: 600))
        window.contentMinSize = NSSize(width: 620, height: 360)
        window.center()
        window.setFrameAutosaveName("SABROMain")
        buildMenu()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit SABRO", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Find", action: #selector(MainController.focusSearch(_:)), keyEquivalent: "f").target = controller
        edit.addItem(withTitle: "Refresh", action: #selector(MainController.refresh(_:)), keyEquivalent: "r").target = controller
        editItem.submenu = edit
        NSApp.mainMenu = main
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
