import AVFoundation
import CoreImage
import CoreLocation
import Foundation
import ImageIO
import MapKit
import Photos
import SQLite3
import UniformTypeIdentifiers

typealias JSON = [String: Any]
let adjustmentIdentifier = "local.jingxu-photos"
let legacyAdjustmentIdentifiers: Set<String> = ["local.jingxu-photos", "local.mac-photo-workflow"]
let pendingTitle = "修图 · 待审核"
let approvedTitle = "修图 · 通过"
let redoTitle = "修图 · 重修"
let rejectedTitle = "修图 · 不修"
let previewPrefix = "JingxuPhotos-Preview-"
let managedPrefixes = ["JingxuPhotos-Preview-", "MacPhotoWorkflow-Preview-"]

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

func resourceFilename(_ resource: PHAssetResource) -> String {
    if #available(macOS 27.0, *) {
        return resource.filename ?? ""
    } else {
        return resource.originalFilename
    }
}

func isManagedPreviewName(_ name: String) -> Bool {
    managedPrefixes.contains { name.hasPrefix($0) }
}

func photoAccess() throws {
    var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    if status == .notDetermined {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { allowed in
            DispatchQueue.main.async { status = allowed }
        }
        _ = wait(180) { status != .notDetermined }
    }
    guard status == .authorized else {
        throw FlowError("Photos access is \(status.rawValue). Allow Jingxu Photos in System Settings → Privacy & Security → Photos.")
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

func sharedAlbum(_ name: String) throws -> PHAssetCollection? {
    let options = PHFetchOptions()
    options.predicate = NSPredicate(format: "localizedTitle == %@", name)
    let result = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumCloudShared, options: options)
    guard result.count <= 1 else { throw FlowError("Several shared albums have the same name: \(name)") }
    return result.firstObject
}

func sharedAlbumsList() -> JSON {
    let collections = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumCloudShared, options: nil)
    var entries = [JSON]()
    for index in 0..<collections.count {
        let col = collections.object(at: index)
        let opts = PHFetchOptions()
        opts.includeAssetSourceTypes = [.typeCloudShared]
        opts.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        let assets = PHAsset.fetchAssets(in: col, options: opts)
        entries.append([
            "title": col.localizedTitle ?? "",
            "images": assets.count,
        ])
    }
    entries.sort { ($0["title"] as? String ?? "") < ($1["title"] as? String ?? "") }
    return ["albums": entries]
}

func asset(_ id: String) -> PHAsset? {
    PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
}
func sharedAsset(_ id: String) -> PHAsset? {
    let opts = PHFetchOptions()
    opts.includeAssetSourceTypes = [.typeCloudShared]
    return PHAsset.fetchAssets(withLocalIdentifiers: [id], options: opts).firstObject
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
    guard isManagedPreviewName(expected), let resource = originalPhoto(asset) else { return false }
    return resourceFilename(resource) == expected
}

func select(_ request: JSON) throws -> PHFetchResult<PHAsset> {
    let opts = PHFetchOptions()
    opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
    let isShared = (request["sharedAlbum"] as? String) != nil || (request["source"] as? String) == "shared-album"
    if isShared {
        opts.includeAssetSourceTypes = [.typeCloudShared]
    }
    var filters = [NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)]
    if let days = request["days"] as? Int {
        let start = Date().addingTimeInterval(Double(-days) * 86_400)
        filters.append(NSPredicate(format: "creationDate >= %@", start as NSDate))
    }
    opts.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: filters)
    if let ids = request["assetIDs"] as? [String] {
        return PHAsset.fetchAssets(withLocalIdentifiers: ids, options: opts)
    }
    if let sharedName = request["sharedAlbum"] as? String {
        guard let selected = try sharedAlbum(sharedName) else { throw FlowError("Shared album not found: \(sharedName)") }
        return PHAsset.fetchAssets(in: selected, options: opts)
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
    if request["action"] as? String == "validate-params" {
        let params = try decode(Parameters.self, request["parameters"])
        try params.validated()
        return ["valid": true, "parameters": try json(params)]
    }
    let templates = try decode([Template].self, request["templates"])
    for template in templates { try template.validated() }
    guard Set(templates.map(\.id)).count == templates.count else { throw FlowError("Duplicate template IDs") }
    if request["action"] as? String == "validate" {
        return ["templates": templates.map(\.id)]
    }
    let customParams: Parameters?
    if let rawParams = request["parameters"] {
        let decoded = try decode(Parameters.self, rawParams)
        try decoded.validated()
        customParams = decoded
    } else {
        customParams = nil
    }
    let recipeName = request["recipe"] as? String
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
                 read: () throws -> (CIImage, ImageTraits)) {
        var metadata = extras
        metadata["id"] = id
        metadata["name"] = name
        metadata["source"] = source
        do {
            let (image, traits) = try read()
            let path = dir.appendingPathComponent("\(UUID().uuidString.lowercased()).jpg")
            let outcome = try pipeline.analyze(
                image, traits: traits, templates: templates,
                customParameters: customParams, recipeName: recipeName,
                includeBalanced: balanced, forceLandscape: forceLandscape, preview: path
            )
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
                (try pipeline.read(url), try pipeline.traits(for: url))
            }
        }
    } else {
        let selection = try select(request)
        let limit = request["limit"] as? Int ?? 12
        let sharedName = request["sharedAlbum"] as? String
        let isShared = sharedName != nil || (request["source"] as? String) == "shared-album"
        let itemSource = isShared ? "shared-album" : "photos"
        var wechat = Set<String>()
        if !isShared, let db = request["db"] as? String {
            do { wechat = try sourceAppIDs(URL(fileURLWithPath: db)) }
            catch { metadataWarning = describe(error) }
        }
        for index in 0..<selection.count {
            if items.count >= limit { break }
            let item = selection.object(at: index)
            if item.mediaSubtypes.contains(.photoScreenshot) { skippedScreenshots += 1; continue }
            if !isShared, let uuid = item.localIdentifier.split(separator: "/").first?.lowercased(), wechat.contains(uuid) {
                skippedWeChat += 1
                continue
            }
            let resources = PHAssetResource.assetResources(for: item)
            let photoResource = resources.first { $0.type == .photo } ?? resources.first { $0.type == .fullSizePhoto }
            let name = photoResource.map(resourceFilename).flatMap { $0.isEmpty ? nil : $0 } ?? item.localIdentifier
            if isManagedPreviewName(name) { skippedManaged += 1; continue }
            let live = item.mediaSubtypes.contains(.photoLive)
            let edited = !isShared && resources.contains { $0.type == .adjustmentData }
            var extras: JSON = ["version": version(item), "live": live, "existingEdit": edited]
            if let sharedName { extras["sharedAlbum"] = sharedName }
            process(id: item.localIdentifier, name: name, source: itemSource, extras: extras) {
                let (data, orientation) = try photoImage(item, network: network)
                return try pipeline.traits(for: data, orientation: orientation)
            }
        }
    }
    var result: JSON = ["items": items, "skippedScreenshots": skippedScreenshots,
                        "skippedManagedPreviews": skippedManaged, "skippedWeChat": skippedWeChat]
    if let metadataWarning { result["sourceWarning"] = metadataWarning }
    return result
}

func reviewAlbums() throws -> (PHAssetCollection?, PHAssetCollection?, PHAssetCollection?, PHAssetCollection?) {
    (try album(pendingTitle), try album(approvedTitle), try album(redoTitle), try album(rejectedTitle))
}

let systemKeywordPrefix = "jx:"
let systemCaptionPrefix = "[景序]"

func extractUserNote(from rawCaption: String) -> String {
    let kept = rawCaption
        .components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty && !$0.hasPrefix(systemCaptionPrefix) }
    return kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
}

func readPhotoAnnotations(_ url: URL, uuids: Set<String>) throws -> [String: (keywords: [String], caption: String)] {
    guard !uuids.isEmpty else { return [:] }
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
        throw FlowError("Could not read Photos annotations database")
    }
    sqlite3_busy_timeout(db, 1500)
    var out = [String: (keywords: [String], caption: String)]()

    // 1. Read captions from ZASSET -> ZADDITIONALASSETATTRIBUTES -> ZASSETDESCRIPTION
    let capSQL = """
    SELECT lower(p.ZUUID), coalesce(d.ZLONGDESCRIPTION, '')
    FROM ZASSET p
    JOIN ZADDITIONALASSETATTRIBUTES a ON a.ZASSET = p.Z_PK
    LEFT JOIN ZASSETDESCRIPTION d ON d.Z_PK = a.ZASSETDESCRIPTION
    WHERE coalesce(d.ZLONGDESCRIPTION, '') != ''
    """
    var capStmt: OpaquePointer?
    defer { sqlite3_finalize(capStmt) }
    if sqlite3_prepare_v2(db, capSQL, -1, &capStmt, nil) == SQLITE_OK, let capStmt {
        while sqlite3_step(capStmt) == SQLITE_ROW {
            guard let uPtr = sqlite3_column_text(capStmt, 0),
                  let dPtr = sqlite3_column_text(capStmt, 1) else { continue }
            let uuid = String(cString: uPtr)
            guard uuids.contains(uuid) else { continue }
            let desc = String(cString: dPtr)
            var entry = out[uuid] ?? (keywords: [], caption: "")
            entry.caption = desc
            out[uuid] = entry
        }
    }

    // 2. Dynamically discover Core Data keyword join table (Z_<N>KEYWORDS) across macOS versions
    var joinTable: String?
    var attrCol: String?
    var kwCol: String?
    var tblStmt: OpaquePointer?
    defer { sqlite3_finalize(tblStmt) }
    if sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type='table' AND name LIKE 'Z_%KEYWORDS'", -1, &tblStmt, nil) == SQLITE_OK, let tblStmt {
        while sqlite3_step(tblStmt) == SQLITE_ROW {
            if let nPtr = sqlite3_column_text(tblStmt, 0) {
                let candidate = String(cString: nPtr)
                if candidate.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) {
                    joinTable = candidate
                    break
                }
            }
        }
    }
    if let joinTable {
        var pragmaStmt: OpaquePointer?
        defer { sqlite3_finalize(pragmaStmt) }
        if sqlite3_prepare_v2(db, "PRAGMA table_info(\(joinTable))", -1, &pragmaStmt, nil) == SQLITE_OK, let pragmaStmt {
            while sqlite3_step(pragmaStmt) == SQLITE_ROW {
                if let cPtr = sqlite3_column_text(pragmaStmt, 1) {
                    let col = String(cString: cPtr)
                    if col.hasSuffix("ASSETATTRIBUTES") { attrCol = col }
                    else if col.hasSuffix("KEYWORDS") { kwCol = col }
                }
            }
        }
    }
    if let joinTable, let attrCol, let kwCol {
        let kwSQL = """
        SELECT lower(p.ZUUID), k.ZTITLE
        FROM ZASSET p
        JOIN ZADDITIONALASSETATTRIBUTES a ON a.ZASSET = p.Z_PK
        JOIN \(joinTable) j ON j.\(attrCol) = a.Z_PK
        JOIN ZKEYWORD k ON k.Z_PK = j.\(kwCol)
        WHERE coalesce(k.ZTITLE, '') != ''
        """
        var kwStmt: OpaquePointer?
        defer { sqlite3_finalize(kwStmt) }
        if sqlite3_prepare_v2(db, kwSQL, -1, &kwStmt, nil) == SQLITE_OK, let kwStmt {
            while sqlite3_step(kwStmt) == SQLITE_ROW {
                guard let uPtr = sqlite3_column_text(kwStmt, 0),
                      let tPtr = sqlite3_column_text(kwStmt, 1) else { continue }
                let uuid = String(cString: uPtr)
                guard uuids.contains(uuid) else { continue }
                let title = String(cString: tPtr).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty else { continue }
                var entry = out[uuid] ?? (keywords: [], caption: "")
                if !entry.keywords.contains(title) {
                    entry.keywords.append(title)
                }
                out[uuid] = entry
            }
        }
    }
    return out
}

func publish(_ request: JSON) throws -> JSON {
    let items = (request["items"] as? [JSON]) ?? []
    guard !items.isEmpty else { return ["items": []] }
    let (pending, approved, redo, rejected) = try reviewAlbums()
    let pendingIDs = memberIDs(pending)
    var found = [String: PHAsset]()
    let expected = Set(items.compactMap { $0["filename"] as? String })
    let reviewAssets = collectionAssets(pending) + collectionAssets(approved) + collectionAssets(redo) + collectionAssets(rejected)
    for existing in reviewAssets {
        if let resource = originalPhoto(existing) {
            let name = resourceFilename(resource)
            if expected.contains(name) {
                if let other = found[name], other.localIdentifier != existing.localIdentifier {
                    throw FlowError("Duplicate managed preview: \(name)")
                }
                found[name] = existing
            }
        }
    }
    var result = [JSON]()
    var newItems = [(key: String, filename: String, url: URL, original: PHAsset?)]()
    var originalsToAdd = [PHAsset]()
    var queuedOriginalIDs = Set<String>()
    for item in items {
        let key = try string(item, "key")
        let filename = try string(item, "filename")
        let origAsset = (item["originalID"] as? String).flatMap { asset($0) }
        if let origAsset, !pendingIDs.contains(origAsset.localIdentifier), !queuedOriginalIDs.contains(origAsset.localIdentifier) {
            originalsToAdd.append(origAsset)
            queuedOriginalIDs.insert(origAsset.localIdentifier)
        }
        guard isManagedPreviewName(filename), filename.hasSuffix(".jpg") else { throw FlowError("Invalid preview filename") }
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
            newItems.append((key: key, filename: filename, url: url, original: origAsset))
        }
    }
    if !newItems.isEmpty || !originalsToAdd.isEmpty {
        try changes {
            let queue = pending.flatMap { PHAssetCollectionChangeRequest(for: $0) }
                ?? PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: pendingTitle)
            if approved == nil { _ = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: approvedTitle) }
            if redo == nil { _ = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: redoTitle) }
            if rejected == nil { _ = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: rejectedTitle) }
            if !originalsToAdd.isEmpty {
                queue.addAssets(originalsToAdd as NSArray)
            }
            for entry in newItems {
                let importer = PHAssetCreationRequest.forAsset()
                if let origDate = entry.original?.creationDate {
                    importer.creationDate = origDate.addingTimeInterval(1.0)
                }
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = entry.filename
                importer.addResource(with: .photo, fileURL: entry.url, options: options)
                if let preview = importer.placeholderForCreatedAsset {
                    queue.addAssets([preview] as NSArray)
                    result.append(["key": entry.key, "previewID": preview.localIdentifier])
                }
            }
        }
    }
    return ["items": result, "albums": [pendingTitle, approvedTitle, redoTitle, rejectedTitle], "pairedOriginalsAdded": originalsToAdd.count]
}

func review(_ request: JSON) throws -> JSON {
    let (pending, approved, redo, rejected) = try reviewAlbums()
    let pendingAssetIDs = memberIDs(pending)
    let approvedAssetIDs = memberIDs(approved)
    let redoAssetIDs = memberIDs(redo)
    let rejectedAssetIDs = memberIDs(rejected)
    let syncPending = (request["syncPending"] as? Bool) ?? true
    let cleanRejected = (request["cleanRejected"] as? Bool) ?? true

    var pairs = [(previewID: String, originalID: String?, filename: String?)]()
    if let itemDicts = request["items"] as? [JSON] {
        for entry in itemDicts {
            if let pid = entry["previewID"] as? String {
                pairs.append((
                    previewID: pid,
                    originalID: entry["originalID"] as? String,
                    filename: entry["filename"] as? String
                ))
            }
        }
    } else {
        for pid in (request["previewIDs"] as? [String] ?? []) {
            pairs.append((previewID: pid, originalID: nil, filename: nil))
        }
    }

    let uuidSet = Set(pairs.compactMap { $0.previewID.split(separator: "/").first?.lowercased() })
    var annotations = [String: (keywords: [String], caption: String)]()
    var annotationWarning: String?
    if let db = request["db"] as? String {
        do { annotations = try readPhotoAnnotations(URL(fileURLWithPath: db), uuids: uuidSet) }
        catch { annotationWarning = describe(error) }
    }

    var toRemoveFromPending = [PHAsset]()
    var seenRemovalIDs = Set<String>()
    var rejectedPreviewsToDelete = [PHAsset]()
    var rejectedDeleteIndices = [Int]()
    var result = [JSON]()
    for (idx, pair) in pairs.enumerated() {
        let id = pair.previewID
        let yes = approvedAssetIDs.contains(id)
        let no = redoAssetIDs.contains(id)
        let skip = rejectedAssetIDs.contains(id)
        let matchCount = (yes ? 1 : 0) + (no ? 1 : 0) + (skip ? 1 : 0)
        let decision = matchCount >= 2 ? "conflict" : skip ? "rejected" : no ? "redo" : yes ? "approved" : "pending"
        let uuid = id.split(separator: "/").first?.lowercased() ?? ""
        let rawAnn = annotations[uuid]
        let allKW = rawAnn?.keywords ?? []
        let sysKW = allKW.filter { $0.hasPrefix(systemKeywordPrefix) }
        let userKW = allKW.filter { !$0.hasPrefix(systemKeywordPrefix) }
        let userNote = rawAnn.map { extractUserNote(from: $0.caption) } ?? ""
        let needsLLM = (decision == "redo") && (!userKW.isEmpty || !userNote.isEmpty)

        let row: JSON = [
            "previewID": id,
            "decision": decision,
            "systemKeywords": sysKW,
            "userKeywords": userKW,
            "userNote": userNote,
            "needsLLM": needsLLM,
        ]
        if syncPending && (decision == "approved" || decision == "redo" || decision == "rejected") {
            if pendingAssetIDs.contains(id), !seenRemovalIDs.contains(id), let pAsset = asset(id) {
                toRemoveFromPending.append(pAsset)
                seenRemovalIDs.insert(id)
            }
            if let oid = pair.originalID, pendingAssetIDs.contains(oid), !seenRemovalIDs.contains(oid), let oAsset = asset(oid) {
                toRemoveFromPending.append(oAsset)
                seenRemovalIDs.insert(oid)
            }
        }
        if cleanRejected && decision == "rejected",
           let fname = pair.filename,
           id != pair.originalID,
           let pAsset = asset(id),
           managedName(pAsset, expected: fname) {
            rejectedPreviewsToDelete.append(pAsset)
            rejectedDeleteIndices.append(idx)
        }
        result.append(row)
    }

    var removedFromPending = 0
    if let pending, !toRemoveFromPending.isEmpty {
        try changes {
            PHAssetCollectionChangeRequest(for: pending)?.removeAssets(toRemoveFromPending as NSArray)
        }
        removedFromPending = toRemoveFromPending.count
    }

    var rejectedDeleted = 0
    var rejectedCleanupWarning: String?
    if !rejectedPreviewsToDelete.isEmpty {
        do {
            try changes {
                if let rejected {
                    PHAssetCollectionChangeRequest(for: rejected)?.removeAssets(rejectedPreviewsToDelete as NSArray)
                }
                PHAssetChangeRequest.deleteAssets(rejectedPreviewsToDelete as NSArray)
            }
            rejectedDeleted = rejectedPreviewsToDelete.count
            for idx in rejectedDeleteIndices {
                result[idx]["previewDeleted"] = true
            }
        } catch {
            rejectedCleanupWarning = describe(error)
        }
    }

    var out: JSON = [
        "items": result,
        "removedFromPending": removedFromPending,
        "rejectedDeleted": rejectedDeleted,
    ]
    if let annotationWarning { out["annotationWarning"] = annotationWarning }
    if let rejectedCleanupWarning { out["rejectedCleanupWarning"] = rejectedCleanupWarning }
    return out
}

func editingInput(_ item: PHAsset, network: Bool) throws -> PHContentEditingInput {
    let options = PHContentEditingInputRequestOptions()
    options.isNetworkAccessAllowed = network
    options.canHandleAdjustmentData = {
        legacyAdjustmentIdentifiers.contains($0.formatIdentifier) && $0.formatVersion == "1"
    }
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
    guard let adjustment = input.adjustmentData, legacyAdjustmentIdentifiers.contains(adjustment.formatIdentifier),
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
    let avAsset = AVURLAsset(url: url)
    var formatResult: Result<CMFormatDescription, Error>?
    Task {
        do {
            let tracks = try await avAsset.loadTracks(withMediaType: .video)
            guard let track = tracks.first else {
                throw FlowError("Live Photo video track is missing")
            }
            let descriptions = try await track.load(.formatDescriptions)
            guard let format = descriptions.first else {
                throw FlowError("Live Photo video format is unknown")
            }
            DispatchQueue.main.async { formatResult = .success(format) }
        } catch {
            DispatchQueue.main.async { formatResult = .failure(error) }
        }
    }
    guard wait(15, { formatResult != nil }), let formatResult else {
        throw FlowError("Timed out reading Live Photo video format")
    }
    let format = try formatResult.get()
    let transfer = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String ?? ""
    let subType = CMFormatDescriptionGetMediaSubType(format)
    // dvh1, dvhe, dav1, dva1, dvav
    let dolbySubTypes: Set<FourCharCode> = [0x64766831, 0x64766865, 0x64617631, 0x64766131, 0x64766176]
    if transfer.contains("HLG") || transfer.contains("2084") || dolbySubTypes.contains(subType) {
        throw FlowError("HDR Live Photo video is protected from SDR writeback")
    }
}

func imageProperties(at url: URL) -> [String: Any] {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] else {
        return [:]
    }
    return props
}

func checked(_ before: CIImage, after: CIImage, pipeline: ImagePipeline, cap: Double, darkCap: Double = 0.01) throws {
    let initial = try pipeline.metrics(before)
    let next = try pipeline.metrics(after)
    guard next.clippedHighlights <= initial.clippedHighlights + cap,
          next.darkPixels <= initial.darkPixels + darkCap else {
        throw FlowError("Full-resolution render failed the tonal checks; generate a new preview")
    }
}

func writeAssetResource(_ resource: PHAssetResource, to url: URL, network: Bool) throws {
    let options = PHAssetResourceRequestOptions()
    options.isNetworkAccessAllowed = network
    var complete = false
    var problem: Error?
    PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options) { error in
        DispatchQueue.main.async { problem = error; complete = true }
    }
    guard wait(60, { complete }) else { throw FlowError("Timed out reading asset resource") }
    if let problem { throw problem }
}

func realImageExtension(for url: URL) -> String? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let typeID = CGImageSourceGetType(src) as String?,
          let utType = UTType(typeID) else { return nil }
    return utType.preferredFilenameExtension
}

func hasGainMap(at url: URL) -> Bool {
    if CIImage(contentsOf: url, options: [.auxiliaryHDRGainMap: true]) != nil { return true }
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
    return CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil
        || CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil
}

func normalizedFilename(_ original: String, realExt: String, fallbackStem: String) -> String {
    let base = original.isEmpty ? fallbackStem : URL(fileURLWithPath: original).deletingPathExtension().lastPathComponent
    let stem = base.isEmpty ? fallbackStem : base
    let origExt = URL(fileURLWithPath: original).pathExtension.lowercased()
    let allowedSame: Set<String> = realExt == "jpeg" ? ["jpg", "jpeg"] : [realExt.lowercased()]
    let chosenExt = allowedSame.contains(origExt) && !origExt.isEmpty ? origExt : realExt
    return "\(stem).\(chosenExt)"
}

func cloneSharedAsset(_ shared: PHAsset, targetAlbumTitle: String, expectHDRGainMap: Bool, network: Bool, scratch: URL) throws -> PHAsset {
    let resources = PHAssetResource.assetResources(for: shared)
    let photoRes = resources.first { $0.type == .photo } ?? resources.first { $0.type == .fullSizePhoto }
    let videoRes = shared.mediaSubtypes.contains(.photoLive)
        ? (resources.first { $0.type == .pairedVideo } ?? resources.first { $0.type == .fullSizePairedVideo })
        : nil

    let tag = UUID().uuidString.lowercased()
    let rawTempURL = scratch.appendingPathComponent("shared-photo-raw-\(tag).bin")
    var photoURL: URL?
    var origPhotoName = ""
    var photoName = "SharedPhoto-\(tag).jpg"
    var videoURL: URL?
    var videoName: String?

    defer {
        try? FileManager.default.removeItem(at: rawTempURL)
        if let photoURL { try? FileManager.default.removeItem(at: photoURL) }
        if let videoURL { try? FileManager.default.removeItem(at: videoURL) }
    }

    if let photoRes {
        origPhotoName = resourceFilename(photoRes)
        if (try? writeAssetResource(photoRes, to: rawTempURL, network: network)) != nil,
           let detectedExt = realImageExtension(for: rawTempURL),
           (!expectHDRGainMap || hasGainMap(at: rawTempURL)) {
            let finalURL = scratch.appendingPathComponent("shared-photo-\(tag).\(detectedExt)")
            try FileManager.default.moveItem(at: rawTempURL, to: finalURL)
            photoURL = finalURL
            photoName = normalizedFilename(origPhotoName, realExt: detectedExt, fallbackStem: "SharedPhoto-\(tag)")
        } else {
            try? FileManager.default.removeItem(at: rawTempURL)
        }
    }
    if photoURL == nil {
        let (data, _) = try photoImage(shared, network: network)
        let ext: String
        if let src = CGImageSourceCreateWithData(data as CFData, nil),
           let typeID = CGImageSourceGetType(src) as String?,
           let utType = UTType(typeID),
           let preferred = utType.preferredFilenameExtension {
            ext = preferred
        } else {
            ext = "jpg"
        }
        let dest = scratch.appendingPathComponent("shared-photo-\(tag).\(ext)")
        try data.write(to: dest, options: .atomic)
        photoURL = dest
        photoName = normalizedFilename(origPhotoName, realExt: ext, fallbackStem: "SharedPhoto-\(tag)")
    }
    if let videoRes {
        let origVName = resourceFilename(videoRes)
        let vExt = origVName.isEmpty ? "mov" : (URL(fileURLWithPath: origVName).pathExtension.isEmpty ? "mov" : URL(fileURLWithPath: origVName).pathExtension)
        let vDest = scratch.appendingPathComponent("shared-video-\(tag).\(vExt)")
        if (try? writeAssetResource(videoRes, to: vDest, network: network)) != nil,
           FileManager.default.fileExists(atPath: vDest.path) {
            videoURL = vDest
            videoName = origVName.isEmpty ? "SharedVideo-\(tag).\(vExt)" : origVName
        }
    }

    guard let readyPhotoURL = photoURL else {
        throw FlowError("Could not download shared album photo for cloning")
    }
    let existingTargetAlbum = try album(targetAlbumTitle)
    var createdID: String?
    try changes {
        let creator = PHAssetCreationRequest.forAsset()
        creator.creationDate = shared.creationDate
        creator.location = shared.location
        let pOpts = PHAssetResourceCreationOptions()
        pOpts.originalFilename = photoName
        creator.addResource(with: .photo, fileURL: readyPhotoURL, options: pOpts)
        if let readyVideoURL = videoURL, let readyVideoName = videoName {
            let vOpts = PHAssetResourceCreationOptions()
            vOpts.originalFilename = readyVideoName
            creator.addResource(with: .pairedVideo, fileURL: readyVideoURL, options: vOpts)
        }
        if let placeholder = creator.placeholderForCreatedAsset {
            createdID = placeholder.localIdentifier
            let colReq = existingTargetAlbum.flatMap { PHAssetCollectionChangeRequest(for: $0) }
                ?? PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: targetAlbumTitle)
            colReq.addAssets([placeholder] as NSArray)
        }
    }
    guard let createdID, let cloned = asset(createdID) else {
        throw FlowError("Shared album photo could not be imported into the personal library")
    }
    return cloned
}

func applyOne(_ request: JSON, network: Bool, scratch: URL, trackedImportID: inout String?) throws -> JSON {
    let key = try string(request, "key")
    let source = (request["source"] as? String) ?? "photos"
    let isShared = source == "shared-album"
    let sharedAlbumTitle = request["sharedAlbum"] as? String
    let targetAlbumTitle = isShared ? (sharedAlbumTitle.map { "共享修图 · \($0)" } ?? "共享修图") : nil
    let previewID = try string(request, "previewID")
    let filename = try string(request, "filename")
    let parameters = try decode(Parameters.self, request["parameters"])
    try parameters.validated()
    let (pending, approved, redo, rejected) = try reviewAlbums()

    let original: PHAsset
    if isShared {
        if let existingImportID = request["importedAssetID"] as? String, let imported = asset(existingImportID) {
            trackedImportID = existingImportID
            if PHAssetResource.assetResources(for: imported).contains(where: { $0.type == .adjustmentData }) {
                if editKey(try editingInput(imported, network: network)) == key {
                    var res: JSON = ["key": key, "status": "applied", "recovered": true, "importedAssetID": existingImportID]
                    if let targetAlbumTitle { res["targetAlbum"] = targetAlbumTitle }
                    return res
                }
                throw FlowError("An existing edits stack on the imported shared copy is protected")
            }
            guard let preview = asset(previewID), managedName(preview, expected: filename),
                  !PHAssetResource.assetResources(for: preview).contains(where: { $0.type == .adjustmentData }),
                  memberIDs(approved).contains(previewID), !memberIDs(redo).contains(previewID), !memberIDs(rejected).contains(previewID)
            else { throw FlowError("Preview must be in the approval album only") }
            original = imported
        } else {
            guard let shared = sharedAsset(try string(request, "id")) else {
                throw FlowError("Original shared album asset is missing")
            }
            guard let preview = asset(previewID), managedName(preview, expected: filename),
                  !PHAssetResource.assetResources(for: preview).contains(where: { $0.type == .adjustmentData }),
                  memberIDs(approved).contains(previewID), !memberIDs(redo).contains(previewID), !memberIDs(rejected).contains(previewID)
            else { throw FlowError("Preview must be in the approval album only") }
            guard version(shared) == (request["version"] as? String) else {
                throw FlowError("Shared album photo changed after the plan; start a new plan")
            }
            let requestHDR = request["hdr"] as? Bool == true
            let requestHDRGainMap = request["hdrGainMap"] as? Bool == true
            guard request["raw"] as? Bool != true else {
                throw FlowError("RAW photos are preview-only and will not be modified automatically")
            }
            guard !requestHDR || requestHDRGainMap else {
                throw FlowError("Non-gain-map HDR photos are preview-only")
            }
            let cloned = try cloneSharedAsset(shared, targetAlbumTitle: targetAlbumTitle ?? "共享修图",
                                              expectHDRGainMap: requestHDRGainMap, network: network, scratch: scratch)
            trackedImportID = cloned.localIdentifier
            original = cloned
        }
    } else {
        guard let personal = asset(try string(request, "id")) else { throw FlowError("Original asset is missing") }
        let resources = PHAssetResource.assetResources(for: personal)
        let alreadyEdited = resources.contains { $0.type == .adjustmentData }
        if alreadyEdited {
            if editKey(try editingInput(personal, network: network)) == key {
                return ["key": key, "status": "applied", "recovered": true]
            }
            throw FlowError("An existing edits stack is protected")
        }
        guard let preview = asset(previewID), managedName(preview, expected: filename),
              !PHAssetResource.assetResources(for: preview).contains(where: { $0.type == .adjustmentData }),
              memberIDs(approved).contains(previewID), !memberIDs(redo).contains(previewID), !memberIDs(rejected).contains(previewID)
        else { throw FlowError("Preview must be in the approval album only") }
        guard version(personal) == (request["version"] as? String) else {
            throw FlowError("Original changed after the plan; start a new plan")
        }
        original = personal
    }

    guard let preview = asset(previewID) else { throw FlowError("Preview asset is missing") }
    let requestHDR = request["hdr"] as? Bool == true
    let requestHDRGainMap = request["hdrGainMap"] as? Bool == true
    guard request["raw"] as? Bool != true else {
        throw FlowError("RAW photos are preview-only and will not be modified automatically")
    }
    guard !requestHDR || requestHDRGainMap else {
        throw FlowError("Non-gain-map HDR photos are preview-only")
    }
    let isCustomRecipe = (request["recipe"] as? String) != nil
    let rawCap = request["clippingCap"] as? Double ?? 0
    guard (0...0.05).contains(rawCap) else { throw FlowError("Invalid clipping limit") }
    let cap = isCustomRecipe ? max(rawCap, 0.02) : rawCap
    let darkCap = isCustomRecipe ? 0.035 : 0.01
    let input = try editingInput(original, network: network)
    let output = PHContentEditingOutput(contentEditingInput: input)
    let pipeline = ImagePipeline()
    let adjustment = try JSONSerialization.data(withJSONObject: ["key": key, "parameters": try json(parameters)])
    output.adjustmentData = PHAdjustmentData(formatIdentifier: adjustmentIdentifier, formatVersion: "1", data: adjustment)
    var stillOutputURL: URL?
    var committed = false
    var preservedHDR = false
    defer {
        if !committed, let stillOutputURL { try? FileManager.default.removeItem(at: stillOutputURL) }
    }
    if original.mediaSubtypes.contains(.photoLive) {
        guard let origStillURL = input.fullSizeImageURL else { throw FlowError("Full-resolution Live Photo still unavailable") }
        let traits = try pipeline.traits(for: origStillURL)
        guard !traits.raw else { throw FlowError("RAW Live Photo is preview-only") }
        guard !traits.hdr || traits.hdrGainMap else {
            throw FlowError("Non-gain-map HDR Live Photo still is protected from SDR writeback")
        }
        guard let live = PHLivePhotoEditingContext(livePhotoEditingInput: input) else { throw FlowError("Live Photo context unavailable") }
        try rejectHDRMovie(original, network: network, scratch: scratch)
        try checked(live.fullSizeImage, after: pipeline.render(live.fullSizeImage, parameters), pipeline: pipeline, cap: cap, darkCap: darkCap)
        live.frameProcessor = { frame, _ in pipeline.render(frame.image, parameters) }
        var result: Result<Void, Error>?
        live.saveLivePhoto(to: output, options: nil) { ok, error in
            DispatchQueue.main.async { result = ok ? .success(()) : .failure(error ?? FlowError("Live Photo render failed")) }
        }
        guard wait(90, { result != nil }), let result else { live.cancel(); throw FlowError("Live Photo render timed out") }
        try result.get()
        if traits.hdrGainMap {
            let renderURL = output.renderedContentURL
            var mergedProps = imageProperties(at: renderURL)
            let expectedWidth = mergedProps[kCGImagePropertyPixelWidth as String] as? Int ?? 0
            let expectedHeight = mergedProps[kCGImagePropertyPixelHeight as String] as? Int ?? 0
            if mergedProps[kCGImagePropertyMakerAppleDictionary as String] == nil {
                let origProps = imageProperties(at: origStillURL)
                if let maker = origProps[kCGImagePropertyMakerAppleDictionary as String] {
                    mergedProps[kCGImagePropertyMakerAppleDictionary as String] = maker
                }
            }
            mergedProps[kCGImagePropertyOrientation as String] = 1
            let origSDR = try pipeline.read(origStillURL)
            let sdrEdited = pipeline.render(origSDR, parameters)
            guard Int(sdrEdited.extent.width.rounded()) == expectedWidth,
                  Int(sdrEdited.extent.height.rounded()) == expectedHeight else {
                throw FlowError("HDR Live Photo dimensions did not match the rendered still; aborted to protect HDR")
            }
            guard let hdrEdited = pipeline.reconstructHDR(sdrEdited: sdrEdited, traits: traits, parameters: parameters) else {
                throw FlowError("Could not reconstruct HDR gain map for Live Photo")
            }
            let targetCS = pipeline.outputColorSpace(for: origSDR)
            try pipeline.writeJPEG(sdrEdited.settingProperties(mergedProps), to: renderURL, colorSpace: targetCS, hdrImage: hdrEdited)
            guard let verified = CIImage(contentsOf: renderURL, options: [.expandToHDR: true]),
                  verified.contentHeadroom > 1.02 else {
                throw FlowError("Rendered Live Photo still failed HDR headroom verification")
            }
            preservedHDR = true
        }
    } else {
        guard let url = input.fullSizeImageURL else { throw FlowError("Full-resolution original unavailable") }
        let traits = try pipeline.traits(for: url)
        guard !traits.raw else { throw FlowError("RAW photos are preview-only and will not be modified automatically") }
        guard !traits.hdr || traits.hdrGainMap else { throw FlowError("Non-gain-map HDR photos are preview-only") }
        let before = try pipeline.read(url)
        let rendered = pipeline.render(before, parameters)
        try checked(before, after: rendered, pipeline: pipeline, cap: cap, darkCap: darkCap)
        var props = imageProperties(at: url)
        props[kCGImagePropertyOrientation as String] = 1
        let renderedWithProps = rendered.settingProperties(props)
        let targetCS = pipeline.outputColorSpace(for: before)
        let hdrEdited = pipeline.reconstructHDR(sdrEdited: rendered, traits: traits, parameters: parameters)
        if traits.hdrGainMap && hdrEdited == nil {
            throw FlowError("Could not reconstruct HDR gain map")
        }
        if output.supportedRenderedContentTypes.contains(.heic),
           let heicURL = try? output.renderedContentURL(for: .heic) {
            stillOutputURL = heicURL
            try pipeline.writeHEIC(renderedWithProps, to: heicURL, colorSpace: targetCS, hdrImage: hdrEdited)
        } else {
            stillOutputURL = output.renderedContentURL
            try pipeline.writeJPEG(renderedWithProps, to: output.renderedContentURL, colorSpace: targetCS, hdrImage: hdrEdited)
        }
        if traits.hdrGainMap {
            guard let checkURL = stillOutputURL,
                  let verified = CIImage(contentsOf: checkURL, options: [.expandToHDR: true]),
                  verified.contentHeadroom > 1.02 else {
                throw FlowError("Rendered still failed HDR headroom verification")
            }
            preservedHDR = true
        }
    }
    guard let latest = asset(original.localIdentifier), version(latest) == version(original),
          !PHAssetResource.assetResources(for: latest).contains(where: { $0.type == .adjustmentData })
    else { throw FlowError("Original changed during rendering; start a new plan") }
    let (_, latestApproval, latestRedo, latestRejected) = try reviewAlbums()
    guard memberIDs(latestApproval).contains(previewID),
          !memberIDs(latestRedo).contains(previewID),
          !memberIDs(latestRejected).contains(previewID),
          let latestPreview = asset(previewID), version(latestPreview) == version(preview) else {
        throw FlowError("Review changed during rendering; check the approval albums")
    }
    let pendingIDs = memberIDs(pending)
    var toRemovePending = [PHAsset]()
    if pendingIDs.contains(previewID) { toRemovePending.append(preview) }
    if !isShared && pendingIDs.contains(latest.localIdentifier) { toRemovePending.append(latest) }
    try changes {
        PHAssetChangeRequest(for: latest).contentEditingOutput = output
        if !toRemovePending.isEmpty, let pending {
            PHAssetCollectionChangeRequest(for: pending)?.removeAssets(toRemovePending as NSArray)
        }
        if let latestApproval {
            PHAssetCollectionChangeRequest(for: latestApproval)?.removeAssets([preview] as NSArray)
        }
    }
    committed = true
    var response: JSON = [
        "key": key,
        "status": "applied",
        "live": original.mediaSubtypes.contains(.photoLive),
        "hdrPreserved": preservedHDR,
    ]
    if let trackedImportID { response["importedAssetID"] = trackedImportID }
    if let targetAlbumTitle { response["targetAlbum"] = targetAlbumTitle }
    return response
}

func apply(_ request: JSON, scratch: URL) -> JSON {
    let items = (request["items"] as? [JSON]) ?? []
    let deletePreviews = (request["deletePreviews"] as? Bool) ?? true
    var previewsToDelete = [PHAsset]()
    var deleteIndices = [Int]()
    var results = [JSON]()
    for (idx, row) in items.enumerated() {
        var trackedImportID = row["importedAssetID"] as? String
        do {
            let outcome = try applyOne(row, network: request["network"] as? Bool == true, scratch: scratch, trackedImportID: &trackedImportID)
            results.append(outcome)
            if deletePreviews, outcome["status"] as? String == "applied",
               let pid = row["previewID"] as? String,
               let filename = row["filename"] as? String,
               let origID = row["id"] as? String,
               pid != origID,
               let preview = asset(pid),
               managedName(preview, expected: filename) {
                previewsToDelete.append(preview)
                deleteIndices.append(idx)
            }
        } catch {
            var out: JSON = ["key": row["key"] ?? "", "status": "blocked", "reason": describe(error)]
            if let trackedImportID { out["importedAssetID"] = trackedImportID }
            results.append(out)
        }
    }
    var deletedCount = 0
    var cleanupWarning: String?
    if !previewsToDelete.isEmpty {
        do {
            try changes { PHAssetChangeRequest.deleteAssets(previewsToDelete as NSArray) }
            deletedCount = previewsToDelete.count
            for idx in deleteIndices {
                results[idx]["previewDeleted"] = true
            }
        } catch {
            cleanupWarning = describe(error)
        }
    }
    var out: JSON = ["items": results, "previewsDeleted": deletedCount]
    if let cleanupWarning { out["previewCleanupWarning"] = cleanupWarning }
    return out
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
    let pending = try album(pendingTitle)
    let pendingIDs = memberIDs(pending)
    var previewsToDelete = [PHAsset]()
    var originalsToUnlink = [PHAsset]()
    var seenUnlink = Set<String>()
    for row in items {
        let id = try string(row, "previewID")
        let filename = try string(row, "filename")
        if let preview = asset(id) {
            guard managedName(preview, expected: filename) else { throw FlowError("Refused to remove a photo not generated by this job") }
            previewsToDelete.append(preview)
        }
        // Only unlink paired originals from Pending album; NEVER delete originals!
        if let origID = row["originalID"] as? String, pendingIDs.contains(origID), !seenUnlink.contains(origID), let orig = asset(origID) {
            originalsToUnlink.append(orig)
            seenUnlink.insert(origID)
        }
    }
    if !previewsToDelete.isEmpty || !originalsToUnlink.isEmpty {
        try changes {
            if !originalsToUnlink.isEmpty, let pending {
                PHAssetCollectionChangeRequest(for: pending)?.removeAssets(originalsToUnlink as NSArray)
            }
            if !previewsToDelete.isEmpty {
                PHAssetChangeRequest.deleteAssets(previewsToDelete as NSArray)
            }
        }
    }
    return ["removed": previewsToDelete.count, "unlinkedOriginals": originalsToUnlink.count]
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
    let includeScreenshots = (request["screenshots"] as? Bool) ?? true
    let wechatAlbumTitle = (request["wechatAlbum"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "微信图片"
    var groups: [String: [PHAsset]] = [:]
    if includeScreenshots { groups["截图归档"] = [] }
    if request["db"] != nil { groups[wechatAlbumTitle] = [] }
    for index in 0..<size {
        let item = selection.object(at: index)
        if includeScreenshots && item.mediaSubtypes.contains(.photoScreenshot) { groups["截图归档"]?.append(item) }
        if let id = item.localIdentifier.split(separator: "/").first?.lowercased(), wechat.contains(id) {
            groups[wechatAlbumTitle]?.append(item)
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

func filterEligibleIncrementalIDs(_ ids: [String]) -> [String] {
    guard !ids.isEmpty else { return [] }
    let opts = PHFetchOptions()
    opts.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
    let fetched = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: opts)
    var eligible = [String]()
    for i in 0..<fetched.count {
        let item = fetched.object(at: i)
        if item.mediaSubtypes.contains(.photoScreenshot) { continue }
        let resources = PHAssetResource.assetResources(for: item)
        if let photoRes = resources.first(where: { $0.type == .photo }),
           isManagedPreviewName(resourceFilename(photoRes)) {
            continue
        }
        eligible.append(item.localIdentifier)
    }
    return eligible
}

func incremental(_ request: JSON) throws -> JSON {
    let library = PHPhotoLibrary.shared()
    let before = library.currentChangeToken
    let encoded = try NSKeyedArchiver.archivedData(withRootObject: before, requiringSecureCoding: true).base64EncodedString()
    guard let saved = request["cursor"] as? String else {
        let initial = try select(request)
        let ids = (0..<initial.count).map { initial.object(at: $0).localIdentifier }
        return ["cursor": encoded, "changed": filterEligibleIncrementalIDs(ids), "removed": []]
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
    return ["cursor": encoded, "changed": filterEligibleIncrementalIDs(changed.sorted()), "removed": removed.sorted()]
}

struct GeoPlace: Codable {
    let city: String
    let context: String
    let full: String
}

func normalizePlaceName(_ raw: String) -> String {
    var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.hasSuffix("特别行政区"), text.count > 5 {
        text = String(text.dropLast(5))
    } else if text.hasSuffix("市"), text.count >= 3 {
        text = String(text.dropLast(1))
    }
    return text
}

func gridKey(for location: CLLocation) -> String {
    let lat = (location.coordinate.latitude * 50.0).rounded() / 50.0
    let lon = (location.coordinate.longitude * 50.0).rounded() / 50.0
    return String(format: "%.2f,%.2f", lat, lon)
}

func reverseGeocode(_ location: CLLocation) -> GeoPlace? {
    let locale = Locale(identifier: "zh_CN")
    if #available(macOS 26.0, *) {
        guard let req = MKReverseGeocodingRequest(location: location) else { return nil }
        req.preferredLocale = locale
        var done = false
        var place: GeoPlace?
        Task {
            do {
                let items = try await req.mapItems
                if let item = items.first {
                    let rep = item.addressRepresentations
                    let rawCity = rep?.cityName ?? item.name ?? ""
                    let context = rep?.cityWithContext(.full) ?? rep?.cityWithContext ?? rawCity
                    let full = rep?.fullAddress(includingRegion: true, singleLine: true) ?? context
                    let city = normalizePlaceName(rawCity.isEmpty ? (context.split(separator: ",").first.map(String.init) ?? "") : rawCity)
                    if !city.isEmpty || !full.isEmpty {
                        let resolved = GeoPlace(city: city, context: context, full: full)
                        DispatchQueue.main.async { place = resolved; done = true }
                        return
                    }
                }
            } catch {}
            DispatchQueue.main.async { done = true }
        }
        _ = wait(12) { done }
        return place
    } else {
        let geocoder = CLGeocoder()
        var done = false
        var place: GeoPlace?
        geocoder.reverseGeocodeLocation(location, preferredLocale: locale) { placemarks, _ in
            var resolved: GeoPlace?
            if let pm = placemarks?.first {
                let rawCity = pm.locality ?? pm.subAdministrativeArea ?? pm.administrativeArea ?? pm.name ?? ""
                let parts = [pm.country, pm.administrativeArea, pm.subAdministrativeArea, pm.locality, pm.subLocality, pm.name]
                    .compactMap { $0 }.filter { !$0.isEmpty }
                let context = [pm.locality, pm.administrativeArea, pm.country].compactMap { $0 }.joined(separator: ", ")
                let city = normalizePlaceName(rawCity)
                if !city.isEmpty || !parts.isEmpty {
                    resolved = GeoPlace(city: city, context: context, full: parts.joined(separator: " "))
                }
            }
            DispatchQueue.main.async { place = resolved; done = true }
        }
        _ = wait(12) { done }
        return place
    }
}

func folder(_ name: String) throws -> PHCollectionList? {
    let options = PHFetchOptions()
    options.predicate = NSPredicate(format: "localizedTitle == %@", name)
    let result = PHCollectionList.fetchCollectionLists(with: .folder, subtype: .regularFolder, options: options)
    guard result.count <= 1 else { throw FlowError("Several Photos folders have the same name: \(name)") }
    return result.firstObject
}

func loadGeoCache(_ url: URL) -> [String: GeoPlace] {
    guard let data = try? Data(contentsOf: url),
          let decoded = try? JSONDecoder().decode([String: GeoPlace].self, from: data) else {
        return [:]
    }
    return decoded
}

func saveGeoCache(_ cache: [String: GeoPlace], to url: URL) {
    if let data = try? JSONEncoder().encode(cache) {
        try? data.write(to: url, options: .atomic)
    }
}

func trips(_ request: JSON) throws -> JSON {
    let opts = PHFetchOptions()
    opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
    let includeVideos = request["includeVideos"] as? Bool == true
    let includeScreenshots = request["includeScreenshots"] as? Bool == true
    var filters = [NSPredicate]()
    if includeVideos {
        filters.append(NSPredicate(format: "mediaType == %d OR mediaType == %d",
                                   PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue))
    } else {
        filters.append(NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue))
    }
    if let fromTS = request["fromTimestamp"] as? Double {
        filters.append(NSPredicate(format: "creationDate >= %@", Date(timeIntervalSince1970: fromTS) as NSDate))
    } else if let days = request["days"] as? Int {
        let start = Date().addingTimeInterval(Double(-days) * 86_400)
        filters.append(NSPredicate(format: "creationDate >= %@", start as NSDate))
    }
    if let toTS = request["toTimestamp"] as? Double {
        filters.append(NSPredicate(format: "creationDate <= %@", Date(timeIntervalSince1970: toTS) as NSDate))
    }
    opts.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: filters)
    let selection = PHAsset.fetchAssets(with: opts)
    let limit = request["limit"] as? Int ?? 1000
    let targetPlaces = ((request["places"] as? [String]) ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    let excludePlaces = ((request["excludePlaces"] as? [String]) ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    let includeHome = request["includeHome"] as? Bool == true
    let minPhotos = request["minPhotos"] as? Int ?? (targetPlaces.isEmpty ? 3 : 1)
    let folderName = (request["folder"] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
    let cacheURL = (request["cachePath"] as? String).map { URL(fileURLWithPath: $0) }
    var cache = cacheURL.map(loadGeoCache) ?? [:]
    var cacheDirty = false

    struct Candidate {
        let asset: PHAsset
        let key: String
        let created: Date
        let year: Int
        let month: Int
        let dayKey: String
        let monthKey: String
    }

    struct NoLocCandidate {
        let asset: PHAsset
        let created: Date
        let year: Int
        let month: Int
        let dayKey: String
    }

    let calendar = Calendar.current
    var candidates = [Candidate]()
    var noLocCandidates = [NoLocCandidate]()
    var scanned = 0
    var withoutLocation = 0
    var skippedScreenshots = 0
    var skippedManaged = 0
    var cellOrder = [String]()
    var cellSampleLocation = [String: CLLocation]()

    for index in 0..<selection.count {
        if scanned >= limit { break }
        let item = selection.object(at: index)
        if !includeScreenshots && item.mediaSubtypes.contains(.photoScreenshot) {
            skippedScreenshots += 1
            continue
        }
        if item.mediaType == .image, let res = originalPhoto(item), isManagedPreviewName(resourceFilename(res)) {
            skippedManaged += 1
            continue
        }
        scanned += 1
        guard let created = item.creationDate else {
            withoutLocation += 1
            continue
        }
        let comps = calendar.dateComponents([.year, .month, .day], from: created)
        guard let year = comps.year, let month = comps.month, let day = comps.day else { continue }
        let dayKey = String(format: "%04d-%02d-%02d", year, month, day)
        let monthKey = String(format: "%04d-%02d", year, month)
        guard let location = item.location else {
            withoutLocation += 1
            noLocCandidates.append(NoLocCandidate(asset: item, created: created, year: year, month: month, dayKey: dayKey))
            continue
        }
        let key = gridKey(for: location)
        if cellSampleLocation[key] == nil {
            cellSampleLocation[key] = location
            cellOrder.append(key)
        }
        candidates.append(Candidate(asset: item, key: key, created: created, year: year, month: month, dayKey: dayKey, monthKey: monthKey))
    }

    var cachedCells = 0
    var geocodedCells = 0
    var failedCells = 0
    for key in cellOrder {
        if cache[key] != nil {
            cachedCells += 1
            continue
        }
        guard let loc = cellSampleLocation[key] else { continue }
        if geocodedCells > 0 {
            Thread.sleep(forTimeInterval: 0.08)
        }
        if let place = reverseGeocode(loc) {
            cache[key] = place
            cacheDirty = true
            geocodedCells += 1
        } else {
            failedCells += 1
        }
    }
    if cacheDirty, let cacheURL {
        saveGeoCache(cache, to: cacheURL)
    }

    // Infer home city purely from GPS active months / days distribution
    var cityMonths = [String: Set<String>]()
    var cityDays = [String: Set<String>]()
    var cityCounts = [String: Int]()
    var totalGeocodedPhotos = 0
    for item in candidates {
        guard let geo = cache[item.key], !geo.city.isEmpty else { continue }
        totalGeocodedPhotos += 1
        cityMonths[geo.city, default: []].insert(item.monthKey)
        cityDays[geo.city, default: []].insert(item.dayKey)
        cityCounts[geo.city, default: 0] += 1
    }
    var detectedHome: String?
    if totalGeocodedPhotos > 0 {
        let ranked = cityCounts.keys.sorted { a, b in
            let dA = cityDays[a]?.count ?? 0, dB = cityDays[b]?.count ?? 0
            if dA != dB { return dA > dB }
            return (cityCounts[a] ?? 0) > (cityCounts[b] ?? 0)
        }
        if let top = ranked.first {
            let months = cityMonths[top]?.count ?? 0
            let days = cityDays[top]?.count ?? 0
            let ratio = Double(cityCounts[top] ?? 0) / Double(totalGeocodedPhotos)
            if ratio >= 0.35 && (months >= 3 || (months >= 2 && days >= 4)) {
                detectedHome = top
            }
        }
    }

    struct GroupKey: Hashable {
        let year: Int
        let month: Int
        let place: String
        var albumTitle: String { "\(year).\(month)·\(place)" }
    }

    func resolvePlace(for geo: GeoPlace) -> String? {
        let haystack = "\(geo.city) \(geo.context) \(geo.full)".lowercased()
        if excludePlaces.contains(where: { haystack.contains($0.lowercased()) }) { return nil }
        if targetPlaces.isEmpty {
            guard !geo.city.isEmpty else { return nil }
            if !includeHome, let home = detectedHome, geo.city == home { return nil }
            return geo.city
        }
        if let hit = targetPlaces.first(where: { haystack.contains($0.lowercased()) }) {
            return normalizePlaceName(hit)
        }
        return nil
    }

    var grouped = [GroupKey: [PHAsset]]()
    var datedAnchors = [(date: Date, dayKey: String, geo: GeoPlace)]()
    for item in candidates {
        guard let geo = cache[item.key] else { continue }
        datedAnchors.append((date: item.created, dayKey: item.dayKey, geo: geo))
        guard let placeLabel = resolvePlace(for: geo), !placeLabel.isEmpty else { continue }
        let gk = GroupKey(year: item.year, month: item.month, place: placeLabel)
        grouped[gk, default: []].append(item.asset)
    }

    // Temporal interpolation for non-GPS indoor photos taken within the same trip window
    datedAnchors.sort { $0.date < $1.date }
    var inferredCount = 0
    if !datedAnchors.isEmpty {
        for item in noLocCandidates {
            var beforeAnchor: (delta: TimeInterval, geo: GeoPlace)?
            var afterAnchor: (delta: TimeInterval, geo: GeoPlace)?
            for anchor in datedAnchors where anchor.dayKey == item.dayKey {
                let diff = anchor.date.timeIntervalSince(item.created)
                if diff <= 0 {
                    let absDiff = -diff
                    if absDiff <= 7200, beforeAnchor == nil || absDiff < beforeAnchor!.delta {
                        beforeAnchor = (absDiff, anchor.geo)
                    }
                } else {
                    if diff <= 7200, afterAnchor == nil || diff < afterAnchor!.delta {
                        afterAnchor = (diff, anchor.geo)
                    }
                }
            }
            var chosenGeo: GeoPlace?
            if let b = beforeAnchor, let a = afterAnchor, b.geo.city == a.geo.city {
                chosenGeo = b.geo
            } else if let b = beforeAnchor, b.delta <= 3600, afterAnchor == nil {
                chosenGeo = b.geo
            } else if let a = afterAnchor, a.delta <= 3600, beforeAnchor == nil {
                chosenGeo = a.geo
            }
            if let geo = chosenGeo, let placeLabel = resolvePlace(for: geo), !placeLabel.isEmpty {
                let gk = GroupKey(year: item.year, month: item.month, place: placeLabel)
                grouped[gk, default: []].append(item.asset)
                inferredCount += 1
            }
        }
    }

    let sortedGroups = grouped
        .filter { $0.value.count >= minPhotos }
        .sorted {
            if $0.key.year != $1.key.year { return $0.key.year < $1.key.year }
            if $0.key.month != $1.key.month { return $0.key.month < $1.key.month }
            return $0.key.place < $1.key.place
        }

    var summary = [JSON]()
    var operations = [(String, PHAssetCollection?, [PHAsset])]()
    for (gk, assets) in sortedGroups {
        let title = gk.albumTitle
        let existingAlbum = try album(title)
        let existingIDs = memberIDs(existingAlbum)
        let toAdd = assets.filter { !existingIDs.contains($0.localIdentifier) }
        summary.append([
            "album": title,
            "year": gk.year,
            "month": gk.month,
            "place": gk.place,
            "matched": assets.count,
            "toAdd": toAdd.count,
        ])
        if existingAlbum == nil || !toAdd.isEmpty {
            operations.append((title, existingAlbum, toAdd))
        }
    }

    let commit = request["commit"] as? Bool == true
    if commit, !operations.isEmpty {
        let existingFolder = try folderName.flatMap { try folder($0) }
        try changes {
            var newAlbums = [PHObjectPlaceholder]()
            for (title, existingAlbum, additions) in operations {
                if let existingAlbum {
                    if !additions.isEmpty {
                        PHAssetCollectionChangeRequest(for: existingAlbum)?.addAssets(additions as NSArray)
                    }
                } else {
                    let createReq = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
                    if !additions.isEmpty {
                        createReq.addAssets(additions as NSArray)
                    }
                    newAlbums.append(createReq.placeholderForCreatedAssetCollection)
                }
            }
            if let folderName, !newAlbums.isEmpty {
                let folderReq = existingFolder.flatMap { PHCollectionListChangeRequest(for: $0) }
                    ?? PHCollectionListChangeRequest.creationRequestForCollectionList(withTitle: folderName)
                folderReq.addChildCollections(newAlbums as NSArray)
            }
        }
    }

    let discoveredCities: [JSON] = cityCounts
        .sorted { $0.value > $1.value }
        .map { city, count in
            ["city": city, "photos": count, "days": cityDays[city]?.count ?? 0, "months": cityMonths[city]?.count ?? 0]
        }

    var result: JSON = [
        "scanned": scanned,
        "withLocation": candidates.count,
        "withoutLocation": withoutLocation,
        "inferredWithoutLocation": inferredCount,
        "skippedScreenshots": skippedScreenshots,
        "skippedManagedPreviews": skippedManaged,
        "cachedCells": cachedCells,
        "geocodedCells": geocodedCells,
        "failedCells": failedCells,
        "discoveredCities": discoveredCities,
        "includeHome": includeHome,
        "groups": summary,
        "committed": commit,
    ]
    if let detectedHome { result["detectedHome"] = detectedHome }
    if let folderName { result["folder"] = folderName }
    return result
}

func cleanupReviewAlbums(_ request: JSON) throws -> JSON {
    let (pending, approved, redo, rejected) = try reviewAlbums()
    let albums: [(String, PHAssetCollection?)] = [
        (pendingTitle, pending), (approvedTitle, approved), (redoTitle, redo), (rejectedTitle, rejected),
    ]
    var previewsToDelete = [PHAsset]()
    var seenPreviews = Set<String>()
    var unlinks = [(PHAssetCollection, [PHAsset])]()
    var totalUnlinked = 0
    for (_, col) in albums {
        guard let col else { continue }
        var nonPreviews = [PHAsset]()
        for item in collectionAssets(col) {
            if let res = originalPhoto(item), isManagedPreviewName(resourceFilename(res)) {
                if !seenPreviews.contains(item.localIdentifier) {
                    previewsToDelete.append(item)
                    seenPreviews.insert(item.localIdentifier)
                }
            } else {
                nonPreviews.append(item)
            }
        }
        if !nonPreviews.isEmpty {
            unlinks.append((col, nonPreviews))
            totalUnlinked += nonPreviews.count
        }
    }
    let commit = request["commit"] as? Bool == true
    let ensureRejectedAlbum = request["ensureAlbums"] as? Bool == true
    if commit {
        if !unlinks.isEmpty || (ensureRejectedAlbum && rejected == nil) {
            try changes {
                for (col, assets) in unlinks {
                    PHAssetCollectionChangeRequest(for: col)?.removeAssets(assets as NSArray)
                }
                if ensureRejectedAlbum && rejected == nil {
                    _ = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: rejectedTitle)
                }
            }
        }
        if !previewsToDelete.isEmpty {
            try changes {
                PHAssetChangeRequest.deleteAssets(previewsToDelete as NSArray)
            }
        }
    }
    return [
        "eligiblePreviews": previewsToDelete.count,
        "eligibleUnlinkedOriginals": totalUnlinked,
        "removed": commit ? previewsToDelete.count : 0,
        "unlinkedOriginals": commit ? totalUnlinked : 0,
        "albums": [pendingTitle, approvedTitle, redoTitle, rejectedTitle],
        "committed": commit,
    ]
}

func dispatch(_ request: JSON, scratch: URL) throws -> JSON {
    let action = try string(request, "action")
    switch action {
    case "file", "validate", "validate-params": return try plan(request, files: true)
    default: try photoAccess()
    }
    switch action {
    case "doctor": return ["photos": "authorized"]
    case "shared-albums": return sharedAlbumsList()
    case "incremental": return try incremental(request)
    case "photos": return try plan(request, files: false)
    case "archive": return try archive(request)
    case "trips": return try trips(request)
    case "publish": return try publish(request)
    case "review": return try review(request)
    case "apply": return apply(request, scratch: scratch)
    case "revert": return try revert(request)
    case "cleanup": return try cleanup(request)
    case "cleanup-albums": return try cleanupReviewAlbums(request)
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
