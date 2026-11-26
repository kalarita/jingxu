import AVFoundation
import CoreImage
import Foundation
import ImageIO
import Photos
import SQLite3
import UniformTypeIdentifiers

typealias JSON = [String: Any]
let adjustmentIdentifier = "local.mac-photo-workflow"
let pendingTitle = "修图 · 待审核"
let approvedTitle = "修图 · 通过"
let redoTitle = "修图 · 重修"
let previewPrefix = "MacPhotoWorkflow-Preview-"

func json(_ value: some Encodable) throws -> Any {
    try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
}
func decode<T: Decodable>(_ type: T.Type, _ value: Any?) throws -> T {
    guard let value else { throw FlowError("Missing \(T.self)") }
    return try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed))
}
func string(_ data: JSON, _ key: String) throws -> String {
    guard let value = data[key] as? String, !value.isEmpty else { throw FlowError("Missing \(key)") }
    return value
}
func wait(_ limit: TimeInterval, _ until: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(limit)
    while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.08)) }
    return until()
}
func describe(_ error: Error) -> String { (error as NSError).localizedDescription }

func photoAccess() throws {
    var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    if status == .notDetermined {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { allowed in
            DispatchQueue.main.async { status = allowed }
        }
        _ = wait(180) { status != .notDetermined }
    }
    guard status == .authorized else {
        throw FlowError("Photos access is \(status.rawValue). Allow Mac Photo Workflow in System Settings → Privacy & Security → Photos.")
    }
}

func changes(_ operation: @escaping () -> Void) throws {
    var result: Result<Void, Error>?
    PHPhotoLibrary.shared().performChanges(operation) { ok, error in
        DispatchQueue.main.async {
            result = ok ? .success(()) : .failure(error ?? FlowError("PhotoKit rejected the transaction"))
        }
    }
    guard wait(90, { result != nil }), let result else {
        throw FlowError("Photos did not confirm the transaction in time. Check any macOS dialog, then rerun the same command.")
    }
    try result.get()
}

func album(_ name: String) throws -> PHAssetCollection? {
    let options = PHFetchOptions()
    options.predicate = NSPredicate(format: "localizedTitle == %@", name)
    let result = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: options)
    guard result.count <= 1 else { throw FlowError("Several regular albums have the same name: \(name)") }
    return result.firstObject
}

func asset(_ id: String) -> PHAsset? {
    PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
}
func collectionAssets(_ collection: PHAssetCollection?) -> [PHAsset] {
    guard let collection else { return [] }
    let items = PHAsset.fetchAssets(in: collection, options: nil)
    return (0..<items.count).map { items.object(at: $0) }
}
func memberIDs(_ collection: PHAssetCollection?) -> Set<String> {
    Set(collectionAssets(collection).map(\.localIdentifier))
}
func version(_ asset: PHAsset) -> String {
    let stamp = asset.modificationDate?.timeIntervalSinceReferenceDate ?? 0
    return "\(Int64((stamp * 1_000_000).rounded()))/\(asset.pixelWidth)/\(asset.pixelHeight)"
}
func originalPhoto(_ asset: PHAsset) -> PHAssetResource? {
    PHAssetResource.assetResources(for: asset).first { $0.type == .photo }
}
func managedName(_ asset: PHAsset, expected: String) -> Bool {
    expected.hasPrefix(previewPrefix) && originalPhoto(asset)?.originalFilename == expected
}

func select(_ request: JSON) throws -> PHFetchResult<PHAsset> {
    let opts = PHFetchOptions()
    opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
    var filters = [NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)]
    if let days = request["days"] as? Int {
        let start = Date().addingTimeInterval(Double(-days) * 86_400)
        filters.append(NSPredicate(format: "creationDate >= %@", start as NSDate))
    }
    opts.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: filters)
    if let ids = request["assetIDs"] as? [String] {
        return PHAsset.fetchAssets(withLocalIdentifiers: ids, options: opts)
    }
    if let name = request["album"] as? String {
        guard let selected = try album(name) else { throw FlowError("Regular album not found: \(name)") }
        return PHAsset.fetchAssets(in: selected, options: opts)
    }
    return PHAsset.fetchAssets(with: opts)
}

func photoImage(_ item: PHAsset, network: Bool) throws -> (Data, CGImagePropertyOrientation) {
    let opts = PHImageRequestOptions()
    opts.version = .current
    opts.isSynchronous = false
    opts.deliveryMode = .highQualityFormat
    opts.isNetworkAccessAllowed = network
    var result: Result<(Data, CGImagePropertyOrientation), Error>?
    let manager = PHImageManager.default()
    let request = manager.requestImageDataAndOrientation(for: item, options: opts) { data, _, orientation, info in
        guard (info?[PHImageResultIsDegradedKey] as? Bool) != true else { return }
        DispatchQueue.main.async {
            result = data.map { .success(($0, orientation)) } ?? .failure(
                info?[PHImageErrorKey] as? Error ?? FlowError("Original image unavailable; check iCloud or --allow-download"))
        }
    }
    guard wait(35, { result != nil }), let result else {
        manager.cancelImageRequest(request)
        throw FlowError("Photo download timed out")
    }
    return try result.get()
}

func plan(_ request: JSON, files: Bool) throws -> JSON {
    let templates = try decode([Template].self, request["templates"])
    for template in templates { try template.validated() }
    guard Set(templates.map(\.id)).count == templates.count else { throw FlowError("Duplicate template IDs") }
    if request["action"] as? String == "validate" {
        return ["templates": templates.map(\.id)]
    }
    let dir = URL(fileURLWithPath: try string(request, "previewDir"), isDirectory: true)
    let pipeline = ImagePipeline()
    let balanced = request["includeBalanced"] as? Bool == true
    let forceLandscape = request["forceLandscape"] as? Bool == true
    let network = request["network"] as? Bool == true
    let paths = (request["files"] as? [String]) ?? []
    var items = [JSON]()
    var skippedScreenshots = 0
    var skippedManaged = 0
    var skippedWeChat = 0
    var metadataWarning: String?

    func process(id: String, name: String, source: String, extras: JSON,
                 read: () throws -> (CIImage, (hdr: Bool, raw: Bool))) {
        var metadata = extras
        metadata["id"] = id
        metadata["name"] = name
        metadata["source"] = source
        do {
            let (image, traits) = try read()
            let path = dir.appendingPathComponent("\(UUID().uuidString.lowercased()).jpg")
            let outcome = try pipeline.analyze(image, originals: traits, templates: templates,
                                               includeBalanced: balanced, forceLandscape: forceLandscape, preview: path)
            metadata["analysis"] = try json(outcome)
        } catch {
            metadata["analysis"] = ["decision": "error", "reason": describe(error)]
        }
        items.append(metadata)
    }
    if files {
        for path in paths {
            let url = URL(fileURLWithPath: path)
            process(id: path, name: url.lastPathComponent, source: "file", extras: [:]) {
                (try pipeline.read(url), try pipeline.characteristics(url))
            }
        }
    } else {
        let selection = try select(request)
        let limit = request["limit"] as? Int ?? 12
        var wechat = Set<String>()
        if let db = request["db"] as? String {
            do { wechat = try sourceAppIDs(URL(fileURLWithPath: db)) }
            catch { metadataWarning = describe(error) }
        }
        for index in 0..<selection.count {
            if items.count >= limit { break }
            let item = selection.object(at: index)
            if item.mediaSubtypes.contains(.photoScreenshot) { skippedScreenshots += 1; continue }
            if let uuid = item.localIdentifier.split(separator: "/").first?.lowercased(), wechat.contains(uuid) {
                skippedWeChat += 1
                continue
            }
            let resources = PHAssetResource.assetResources(for: item)
            let name = resources.first { $0.type == .photo }?.originalFilename ?? item.localIdentifier
            if name.hasPrefix(previewPrefix) { skippedManaged += 1; continue }
            let live = item.mediaSubtypes.contains(.photoLive)
            let edited = resources.contains { $0.type == .adjustmentData }
            process(id: item.localIdentifier, name: name, source: "photos",
                    extras: ["version": version(item), "live": live, "existingEdit": edited]) {
                let (data, orientation) = try photoImage(item, network: network)
                guard let image = CIImage(data: data) else { throw FlowError("Photo data cannot be decoded") }
                let decodeOptions: [CIImageOption: Any] = [.expandToHDR: true]
                let expanded = CIImage(data: data, options: decodeOptions)
                let source = CGImageSourceCreateWithData(data as CFData, nil)
                let raw = source.flatMap { CGImageSourceGetType($0) }.flatMap { UTType($0 as String) }?.conforms(to: .rawImage) == true
                let gainMap = source.flatMap { CGImageSourceCopyAuxiliaryDataInfoAtIndex($0, 0, kCGImageAuxiliaryDataTypeHDRGainMap) }
                return (image.oriented(orientation), ((expanded?.contentHeadroom ?? 1) > 1.02 || gainMap != nil, raw))
            }
        }
    }
    var result: JSON = ["items": items, "skippedScreenshots": skippedScreenshots,
                        "skippedManagedPreviews": skippedManaged, "skippedWeChat": skippedWeChat]
    if let metadataWarning { result["sourceWarning"] = metadataWarning }
    return result
}

func reviewAlbums() throws -> (PHAssetCollection?, PHAssetCollection?, PHAssetCollection?) {
    (try album(pendingTitle), try album(approvedTitle), try album(redoTitle))
}

func publish(_ request: JSON) throws -> JSON {
    let items = (request["items"] as? [JSON]) ?? []
    guard !items.isEmpty else { return ["items": []] }
    let (pending, approved, redo) = try reviewAlbums()
    var found = [String: PHAsset]()
    let expected = Set(items.compactMap { $0["filename"] as? String })
    let reviewAssets = collectionAssets(pending) + collectionAssets(approved) + collectionAssets(redo)
    for existing in reviewAssets {
        if let name = originalPhoto(existing)?.originalFilename, expected.contains(name) {
            if let other = found[name], other.localIdentifier != existing.localIdentifier {
                throw FlowError("Duplicate managed preview: \(name)")
            }
            found[name] = existing
        }
    }
    var result = [JSON]()
    var newItems = [(String, String, URL)]()
    for item in items {
        let key = try string(item, "key")
        let filename = try string(item, "filename")
        guard filename.hasPrefix(previewPrefix), filename.hasSuffix(".jpg") else { throw FlowError("Invalid preview filename") }
        if let known = item["previewID"] as? String {
            guard let existing = asset(known), managedName(existing, expected: filename) else {
                throw FlowError("An existing preview for \(key) is missing. Create a new plan to republish it.")
            }
            result.append(["key": key, "previewID": known])
        } else if let existing = found[filename] {
            result.append(["key": key, "previewID": existing.localIdentifier])
        } else {
            let url = URL(fileURLWithPath: try string(item, "path"))
            guard FileManager.default.isReadableFile(atPath: url.path) else { throw FlowError("Local preview file is missing") }
            newItems.append((key, filename, url))
        }
    }
    if !newItems.isEmpty {
        try changes {
            let queue = pending.flatMap { PHAssetCollectionChangeRequest(for: $0) }
                ?? PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: pendingTitle)
            if approved == nil { _ = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: approvedTitle) }
            if redo == nil { _ = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: redoTitle) }
            for (key, filename, url) in newItems {
                let importer = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = filename
                importer.addResource(with: .photo, fileURL: url, options: options)
                if let preview = importer.placeholderForCreatedAsset {
                    queue.addAssets([preview] as NSArray)
                    result.append(["key": key, "previewID": preview.localIdentifier])
                }
            }
        }
    }
    return ["items": result, "albums": [pendingTitle, approvedTitle, redoTitle]]
}

func review(_ request: JSON) throws -> JSON {
    let (_, approved, redo) = try reviewAlbums()
    let approvedAssetIDs = memberIDs(approved)
    let redoAssetIDs = memberIDs(redo)
    let ids = request["previewIDs"] as? [String] ?? []
    let result: [JSON] = ids.map { id in
        let yes = approvedAssetIDs.contains(id)
        let no = redoAssetIDs.contains(id)
        return ["previewID": id, "decision": yes && no ? "conflict" : no ? "redo" : yes ? "approved" : "pending"]
    }
    return ["items": result]
}

func editingInput(_ item: PHAsset, network: Bool) throws -> PHContentEditingInput {
    let options = PHContentEditingInputRequestOptions()
    options.isNetworkAccessAllowed = network
    options.canHandleAdjustmentData = { $0.formatIdentifier == adjustmentIdentifier && $0.formatVersion == "1" }
    var done = false
    var input: PHContentEditingInput?
    let request = item.requestContentEditingInput(with: options) { data, _ in
        DispatchQueue.main.async { input = data; done = true }
    }
    guard wait(35, { done }), let input else {
        if !done { item.cancelContentEditingInputRequest(request) }
        throw FlowError("Editing input unavailable")
    }
    return input
}
func editKey(_ input: PHContentEditingInput) -> String? {
    guard let adjustment = input.adjustmentData, adjustment.formatIdentifier == adjustmentIdentifier,
          let values = (try? JSONSerialization.jsonObject(with: adjustment.data)) as? JSON else { return nil }
    return values["key"] as? String
}

func rejectHDRMovie(_ item: PHAsset, network: Bool, scratch: URL) throws {
    guard let movie = PHAssetResource.assetResources(for: item).first(where: { $0.type == .pairedVideo }) else {
        throw FlowError("The Live Photo has no original paired video")
    }
    let url = scratch.appendingPathComponent("motion-\(UUID().uuidString).mov")
    defer { try? FileManager.default.removeItem(at: url) }
    let options = PHAssetResourceRequestOptions()
    options.isNetworkAccessAllowed = network
    var complete = false
    var problem: Error?
    PHAssetResourceManager.default().writeData(for: movie, toFile: url, options: options) { error in
        DispatchQueue.main.async { problem = error; complete = true }
    }
    guard wait(40, { complete }) else { throw FlowError("Could not inspect the Live Photo video") }
    if let problem { throw problem }
    let track = AVURLAsset(url: url).tracks(withMediaType: .video).first
    guard let description = track?.formatDescriptions.first else { throw FlowError("Live Photo video format is unknown") }
    let format = description as! CMFormatDescription
    let transfer = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String ?? ""
    let subType = CMFormatDescriptionGetMediaSubType(format)
    if transfer.contains("HLG") || transfer.contains("2084") || [0x64766831, 0x64766865].contains(subType) {
        throw FlowError("HDR Live Photo video is protected from SDR writeback")
    }
}

func checked(_ before: CIImage, after: CIImage, pipeline: ImagePipeline, cap: Double) throws {
    let initial = try pipeline.metrics(before)
    let next = try pipeline.metrics(after)
    guard next.clippedHighlights <= initial.clippedHighlights + cap,
          next.darkPixels <= initial.darkPixels + 0.01 else {
        throw FlowError("Full-resolution render failed the tonal checks; generate a new preview")
    }
}

func applyOne(_ request: JSON, network: Bool, scratch: URL) throws -> JSON {
    let key = try string(request, "key")
    guard let original = asset(try string(request, "id")) else { throw FlowError("Original asset is missing") }
    let previewID = try string(request, "previewID")
    let filename = try string(request, "filename")
    let parameters = try decode(Parameters.self, request["parameters"])
    try parameters.validated()
    let (pending, approved, redo) = try reviewAlbums()
    let resources = PHAssetResource.assetResources(for: original)
    let alreadyEdited = resources.contains { $0.type == .adjustmentData }
    if alreadyEdited {
        if editKey(try editingInput(original, network: network)) == key {
            return ["key": key, "status": "applied", "recovered": true]
        }
        throw FlowError("An existing edits stack is protected")
    }
    guard let preview = asset(previewID), managedName(preview, expected: filename),
          !PHAssetResource.assetResources(for: preview).contains(where: { $0.type == .adjustmentData }),
          memberIDs(approved).contains(previewID), !memberIDs(redo).contains(previewID)
    else { throw FlowError("Preview must be in the approval album only") }
    guard version(original) == (request["version"] as? String) else {
        throw FlowError("Original changed after the plan; start a new plan")
    }
    guard request["hdr"] as? Bool != true, request["raw"] as? Bool != true else {
        throw FlowError("HDR and RAW are preview-only")
    }
    let cap = request["clippingCap"] as? Double ?? 0
    guard (0...0.006).contains(cap) else { throw FlowError("Invalid clipping limit") }
    let input = try editingInput(original, network: network)
    let output = PHContentEditingOutput(contentEditingInput: input)
    let pipeline = ImagePipeline()
    let adjustment = try JSONSerialization.data(withJSONObject: ["key": key, "parameters": try json(parameters)])
    output.adjustmentData = PHAdjustmentData(formatIdentifier: adjustmentIdentifier, formatVersion: "1", data: adjustment)
    var stillOutputURL: URL?
    var committed = false
    defer {
        if !committed, let stillOutputURL { try? FileManager.default.removeItem(at: stillOutputURL) }
    }
    if original.mediaSubtypes.contains(.photoLive) {
        guard let live = PHLivePhotoEditingContext(livePhotoEditingInput: input) else { throw FlowError("Live Photo context unavailable") }
        guard live.fullSizeImage.contentHeadroom <= 1.02 else { throw FlowError("HDR Live Photo still is protected") }
        try rejectHDRMovie(original, network: network, scratch: scratch)
        try checked(live.fullSizeImage, after: pipeline.render(live.fullSizeImage, parameters), pipeline: pipeline, cap: cap)
        live.frameProcessor = { frame, _ in pipeline.render(frame.image, parameters) }
        var result: Result<Void, Error>?
        live.saveLivePhoto(to: output, options: nil) { ok, error in
            DispatchQueue.main.async { result = ok ? .success(()) : .failure(error ?? FlowError("Live Photo render failed")) }
        }
        guard wait(90, { result != nil }), let result else { live.cancel(); throw FlowError("Live Photo render timed out") }
        try result.get()
    } else {
        guard let url = input.fullSizeImageURL else { throw FlowError("Full-resolution original unavailable") }
        let traits = try pipeline.characteristics(url)
        guard !traits.hdr && !traits.raw else { throw FlowError("HDR and RAW are preview-only") }
        let before = try pipeline.read(url)
        let rendered = pipeline.render(before, parameters)
        try checked(before, after: rendered, pipeline: pipeline, cap: cap)
        stillOutputURL = output.renderedContentURL
        try pipeline.writeJPEG(rendered, to: output.renderedContentURL)
    }
    guard let latest = asset(original.localIdentifier), version(latest) == version(original),
          !PHAssetResource.assetResources(for: latest).contains(where: { $0.type == .adjustmentData })
    else { throw FlowError("Original changed during rendering; start a new plan") }
    let (_, latestApproval, latestRedo) = try reviewAlbums()
    guard memberIDs(latestApproval).contains(previewID), !memberIDs(latestRedo).contains(previewID),
          let latestPreview = asset(previewID), version(latestPreview) == version(preview) else {
        throw FlowError("Review changed during rendering; check the approval albums")
    }
    let removePending = memberIDs(pending).contains(previewID)
    try changes {
        PHAssetChangeRequest(for: latest).contentEditingOutput = output
        if removePending, let pending { PHAssetCollectionChangeRequest(for: pending)?.removeAssets([preview] as NSArray) }
    }
    committed = true
    return ["key": key, "status": "applied", "live": original.mediaSubtypes.contains(.photoLive)]
}

func apply(_ request: JSON, scratch: URL) -> JSON {
    let items = (request["items"] as? [JSON]) ?? []
    let results: [JSON] = items.map { row in
        do { return try applyOne(row, network: request["network"] as? Bool == true, scratch: scratch) }
        catch { return ["key": row["key"] ?? "", "status": "blocked", "reason": describe(error)] }
    }
    return ["items": results]
}

func revert(_ request: JSON) throws -> JSON {
    let key = try string(request, "key")
    guard let original = asset(try string(request, "id")) else { throw FlowError("Original asset is missing") }
    let input = try editingInput(original, network: false)
    guard editKey(input) == key else { throw FlowError("Latest edit does not belong to this job") }
    let current = asset(original.localIdentifier)
    guard let current, version(current) == version(original) else { throw FlowError("Photo changed before revert") }
    try changes { PHAssetChangeRequest(for: current).revertAssetContentToOriginal() }
    return ["key": key, "status": "reverted"]
}

func cleanup(_ request: JSON) throws -> JSON {
    let items = (request["items"] as? [JSON]) ?? []
    var assets = [PHAsset]()
    for row in items {
        let id = try string(row, "previewID")
        let filename = try string(row, "filename")
        if let preview = asset(id) {
            guard managedName(preview, expected: filename) else { throw FlowError("Refused to remove a photo not generated by this job") }
            assets.append(preview)
        }
    }
    if !assets.isEmpty { try changes { PHAssetChangeRequest.deleteAssets(assets as NSArray) } }
    return ["removed": assets.count]
}

func sourceAppIDs(_ url: URL) throws -> Set<String> {
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
        throw FlowError("Could not read Photos source metadata")
    }
    sqlite3_busy_timeout(db, 1500)
    let sql = """
    SELECT lower(p.ZUUID) FROM ZASSET p JOIN ZADDITIONALASSETATTRIBUTES a ON a.ZASSET = p.Z_PK
    WHERE p.ZKIND = 0 AND coalesce(p.ZTRASHEDSTATE, 0) = 0
    AND (
      lower(trim(a.ZIMPORTEDBYBUNDLEIDENTIFIER)) IN ('com.tencent.xin', 'com.tencent.wechat', 'com.tencent.wechatmac')
      OR lower(trim(a.ZIMPORTEDBYBUNDLEIDENTIFIER)) LIKE 'com.tencent.xin.%'
      OR lower(trim(a.ZIMPORTEDBYDISPLAYNAME)) IN ('微信', 'wechat')
    )
    """
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
        throw FlowError("This Photos database does not expose the expected source fields")
    }
    var ids = Set<String>()
    var state = sqlite3_step(statement)
    while state == SQLITE_ROW {
        if let value = sqlite3_column_text(statement, 0) { ids.insert(String(cString: value)) }
        state = sqlite3_step(statement)
    }
    guard state == SQLITE_DONE else { throw FlowError("Could not finish reading Photos source metadata") }
    return ids
}

func archive(_ request: JSON) throws -> JSON {
    let selection = try select(request)
    let size = min(selection.count, request["limit"] as? Int ?? 100)
    var wechat = Set<String>()
    var sourceProblem: String?
    if let database = request["db"] as? String {
        do { wechat = try sourceAppIDs(URL(fileURLWithPath: database)) }
        catch { sourceProblem = describe(error) }
    }
    var groups: [String: [PHAsset]] = ["截图归档": [], "微信图片": []]
    for index in 0..<size {
        let item = selection.object(at: index)
        if item.mediaSubtypes.contains(.photoScreenshot) { groups["截图归档"]?.append(item) }
        if let id = item.localIdentifier.split(separator: "/").first?.lowercased(), wechat.contains(id) {
            groups["微信图片"]?.append(item)
        }
    }
    var summary = [JSON]()
    var operations = [(String, PHAssetCollection?, [PHAsset])]()
    for (name, matches) in groups.sorted(by: { $0.key < $1.key }) where !matches.isEmpty {
        let target = try album(name)
        let existing = memberIDs(target)
        let add = matches.filter { !existing.contains($0.localIdentifier) }
        summary.append(["album": name, "matched": matches.count, "toAdd": add.count])
        if !add.isEmpty { operations.append((name, target, add)) }
    }
    let commit = request["commit"] as? Bool == true
    if commit, !operations.isEmpty {
        try changes {
            for (name, target, additions) in operations {
                let edit = target.flatMap { PHAssetCollectionChangeRequest(for: $0) }
                    ?? PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: name)
                edit.addAssets(additions as NSArray)
            }
        }
    }
    var result: JSON = ["scanned": size, "groups": summary, "committed": commit]
    if let sourceProblem { result["sourceWarning"] = sourceProblem }
    return result
}

func incremental(_ request: JSON) throws -> JSON {
    let library = PHPhotoLibrary.shared()
    let before = library.currentChangeToken
    let encoded = try NSKeyedArchiver.archivedData(withRootObject: before, requiringSecureCoding: true).base64EncodedString()
    guard let saved = request["cursor"] as? String else {
        let initial = try select(request)
        return ["cursor": encoded, "changed": (0..<initial.count).map { initial.object(at: $0).localIdentifier }, "removed": []]
    }
    guard let data = Data(base64Encoded: saved),
          let token = try NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: data) else {
        throw FlowError("Invalid or unavailable Photos change token")
    }
    var changed = Set<String>()
    var removed = Set<String>()
    let history = try library.fetchPersistentChanges(since: token)
    for change in history {
        guard let detail = try? change.changeDetails(for: .asset) else { continue }
        for id in detail.insertedLocalIdentifiers.union(detail.updatedLocalIdentifiers) {
            removed.remove(id)
            changed.insert(id)
        }
        for id in detail.deletedLocalIdentifiers {
            changed.remove(id)
            removed.insert(id)
        }
    }
    return ["cursor": encoded, "changed": changed.sorted(), "removed": removed.sorted()]
}

func dispatch(_ request: JSON, scratch: URL) throws -> JSON {
    let action = try string(request, "action")
    switch action {
    case "file", "validate": return try plan(request, files: true)
    default: try photoAccess()
    }
    switch action {
    case "doctor": return ["photos": "authorized"]
    case "incremental": return try incremental(request)
    case "photos": return try plan(request, files: false)
    case "archive": return try archive(request)
    case "publish": return try publish(request)
    case "review": return try review(request)
    case "apply": return apply(request, scratch: scratch)
    case "revert": return try revert(request)
    case "cleanup": return try cleanup(request)
    default: throw FlowError("Unknown operation: \(action)")
    }
}

let args = CommandLine.arguments
guard args.count == 3 else { exit(64) }
let requestURL = URL(fileURLWithPath: args[1])
let resultURL = URL(fileURLWithPath: args[2])
let result: JSON
do {
    guard let request = try JSONSerialization.jsonObject(with: Data(contentsOf: requestURL)) as? JSON else {
        throw FlowError("Invalid request")
    }
    result = ["result": try dispatch(request, scratch: requestURL.deletingLastPathComponent())]
} catch {
    result = ["error": describe(error)]
}
do {
    let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
    try data.write(to: resultURL, options: .atomic)
} catch {
    FileHandle.standardError.write(Data(describe(error).utf8))
    exit(1)
}
