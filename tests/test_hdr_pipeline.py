"""End-to-end native pipeline verification for Display P3 SDR and Gain Map HDR preservation."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

SWIFT_HELPER = r"""
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

let linP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
let dispP3 = CGColorSpace(name: CGColorSpace.displayP3)!
let ctx = CIContext(options: [.workingFormat: CIFormat.RGBAh, .workingColorSpace: linP3])

func generateFixtures(dir: URL) throws {
    let w = 256, h = 192
    var sdrPixels = [Float](repeating: 0, count: w * h * 4)
    var hdrPixels = [Float](repeating: 0, count: w * h * 4)
    for y in 0..<h {
        for x in 0..<w {
            let i = (y * w + x) * 4
            // Mid-dark landscape-like gradient + bright sun patch in top right
            let isSun = x > 180 && y > 130
            let baseR: Float = isSun ? 0.92 : 0.08 + 0.14 * Float(y) / Float(h)
            let baseG: Float = isSun ? 0.88 : 0.10 + 0.12 * Float(y) / Float(h)
            let baseB: Float = isSun ? 0.78 : 0.07 + 0.18 * Float(y) / Float(h)
            sdrPixels[i] = baseR; sdrPixels[i+1] = baseG; sdrPixels[i+2] = baseB; sdrPixels[i+3] = 1.0
            let boost: Float = isSun ? 3.2 : 1.0
            hdrPixels[i] = baseR * boost; hdrPixels[i+1] = baseG * boost; hdrPixels[i+2] = baseB * boost; hdrPixels[i+3] = 1.0
        }
    }
    let sdrData = Data(bytes: sdrPixels, count: sdrPixels.count * MemoryLayout<Float>.size)
    let hdrData = Data(bytes: hdrPixels, count: hdrPixels.count * MemoryLayout<Float>.size)
    let sdrImg = CIImage(bitmapData: sdrData, bytesPerRow: w * 16, size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: linP3)
    var hdrImg = CIImage(bitmapData: hdrData, bytesPerRow: w * 16, size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: linP3)
    if #available(macOS 26.0, *) {
        hdrImg = hdrImg.settingContentHeadroom(3.0)
    }

    let sdrURL = dir.appendingPathComponent("fixture_p3_sdr.heic")
    let hdrURL = dir.appendingPathComponent("fixture_p3_hdr.heic")
    try ctx.writeHEIFRepresentation(of: sdrImg, to: sdrURL, format: .RGBA8, colorSpace: dispP3, options: [
        CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.95
    ])
    try ctx.writeHEIFRepresentation(of: sdrImg, to: hdrURL, format: .RGBA8, colorSpace: dispP3, options: [
        .hdrImage: hdrImg,
        CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.95
    ])
}

func inspect(url: URL) -> [String: Any] {
    var info: [String: Any] = ["file": url.lastPathComponent]
    if let src = CGImageSourceCreateWithURL(url as CFURL, nil) {
        info["appleGainMap"] = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil
        info["isoGainMap"] = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil
        if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] {
            info["profileName"] = props[kCGImagePropertyProfileName as String] ?? "none"
            if let iptc = props[kCGImagePropertyIPTCDictionary as String] as? [String: Any] {
                info["iptcKeywords"] = iptc[kCGImagePropertyIPTCKeywords as String] ?? []
                info["iptcCaption"] = iptc[kCGImagePropertyIPTCCaptionAbstract as String] ?? ""
            }
        }
    }
    if let hdr = CIImage(contentsOf: url, options: [.applyOrientationProperty: true, .expandToHDR: true]) {
        info["hdrHeadroom"] = hdr.contentHeadroom
    }
    info["ciAuxGainMap"] = CIImage(contentsOf: url, options: [.auxiliaryHDRGainMap: true]) != nil
    return info
}

let args = CommandLine.arguments
if args.count == 3 && args[1] == "generate" {
    try generateFixtures(dir: URL(fileURLWithPath: args[2], isDirectory: true))
} else if args.count == 3 && args[1] == "inspect" {
    let data = try JSONSerialization.data(withJSONObject: inspect(url: URL(fileURLWithPath: args[2])), options: [.sortedKeys])
    FileHandle.standardOutput.write(data)
} else {
    exit(64)
}
"""


def run(cmd, env=None):
    res = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
    if res.returncode != 0:
        raise RuntimeError(f"Command failed ({res.returncode}): {' '.join(cmd)}\nSTDOUT: {res.stdout}\nSTDERR: {res.stderr}")
    return res.stdout


def main():
    root = Path(__file__).resolve().parents[1]
    photo_cmd = str(root / "scripts" / "photo")
    with tempfile.TemporaryDirectory(prefix="jingxu-hdr-e2e-") as temp:
        tmp = Path(temp)
        state = tmp / "state"
        cache = tmp / "swift-cache"
        helper_src = tmp / "helper.swift"
        helper_bin = tmp / "helper"
        helper_src.write_text(SWIFT_HELPER, encoding="utf-8")
        run(["/usr/bin/xcrun", "swiftc", "-O", "-module-cache-path", str(cache), str(helper_src), "-o", str(helper_bin)])
        run([str(helper_bin), "generate", str(tmp)])

        sdr_in = tmp / "fixture_p3_sdr.heic"
        hdr_in = tmp / "fixture_p3_hdr.heic"
        hdr_in_info = json.loads(run([str(helper_bin), "inspect", str(hdr_in)]))
        assert hdr_in_info["hdrHeadroom"] > 1.5, f"Synthetic HDR fixture failed headroom check: {hdr_in_info}"

        env = {**os.environ, "JINGXU_PHOTOS_STATE": str(state)}
        plan_out = json.loads(run([
            photo_cmd, "plan", "--force-landscape", "--include-balanced", str(sdr_in), str(hdr_in)
        ], env=env))
        by_name = {item["name"]: item for item in plan_out["items"]}

        sdr_item = by_name["fixture_p3_sdr.heic"]
        hdr_item = by_name["fixture_p3_hdr.heic"]
        assert sdr_item["decision"] == "preview" and sdr_item["hdr"] is False and sdr_item["hdrGainMap"] is False, sdr_item
        assert hdr_item["decision"] == "preview" and hdr_item["hdr"] is True and hdr_item["hdrGainMap"] is True, hdr_item

        sdr_preview_info = json.loads(run([str(helper_bin), "inspect", sdr_item["preview"]]))
        hdr_preview_info = json.loads(run([str(helper_bin), "inspect", hdr_item["preview"]]))

        assert sdr_preview_info["profileName"] == "Display P3", f"SDR preview lost Display P3: {sdr_preview_info}"
        assert hdr_preview_info["profileName"] == "Display P3", f"HDR preview lost Display P3: {hdr_preview_info}"
        assert hdr_preview_info["ciAuxGainMap"] is True, f"HDR preview lost Gain Map: {hdr_preview_info}"
        assert hdr_preview_info["hdrHeadroom"] > 1.5, f"HDR preview headroom too low: {hdr_preview_info}"
        assert any(k.startswith("jx:") for k in hdr_preview_info.get("iptcKeywords", [])), f"Missing jx: IPTC keywords: {hdr_preview_info}"
        assert hdr_preview_info.get("iptcCaption", "").startswith("[景序]"), f"Missing [景序] caption: {hdr_preview_info}"

        # Also test explicit iPhone-slider --params-file + --save-recipe on HDR input
        params_file = tmp / "iphone_params.json"
        params_file.write_text(json.dumps({
            "exposure": 10, "brilliance": 15, "highlights": -20, "shadows": 15,
            "contrast": 8, "blackPoint": 5, "vibrance": 12, "warmth": 8, "definition": 10, "sharpness": 8,
        }), encoding="utf-8")
        custom_out = json.loads(run([
            photo_cmd, "plan", "--params-file", str(params_file),
            "--save-recipe", "test-warm-hdr", "--recipe-title", "暖调HDR测试",
            str(hdr_in),
        ], env=env))
        custom_item = custom_out["items"][0]
        assert custom_item["decision"] == "preview" and custom_item["recipe"] == "test-warm-hdr", custom_item
        custom_info = json.loads(run([str(helper_bin), "inspect", custom_item["preview"]]))
        assert custom_info["profileName"] == "Display P3" and custom_info["ciAuxGainMap"] is True and custom_info["hdrHeadroom"] > 1.5, custom_info
        assert "jx:方案=test-warm-hdr" in custom_info.get("iptcKeywords", []), custom_info

        print(
            f"End-to-end HDR pipeline passed: SDR={sdr_preview_info['profileName']}, "
            f"HDR={hdr_preview_info['profileName']} headroom={hdr_preview_info['hdrHeadroom']:.2f} "
            f"(isoGainMap={hdr_preview_info['isoGainMap']}, customHeadroom={custom_info['hdrHeadroom']:.2f}, jxKeywords=OK)"
        )


if __name__ == "__main__":
    main()
