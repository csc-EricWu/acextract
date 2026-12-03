//
//  Operation.swift
//
//  The MIT License (MIT)
//
//  Copyright (c) 2016 Bartosz Janda
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in all
//  copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//  SOFTWARE.

import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Protocols
protocol Operation {
    func read(catalog: AssetsCatalog) throws -> Void
}

struct CompoundOperation: Operation {
    let operations: [Operation]

    func read(catalog: AssetsCatalog) throws {
        for operation in operations {
            try operation.read(catalog: catalog)
        }
    }
}

// MARK: - Helpers
let escapeSeq = "\u{1b}"
let boldSeq = "[1m"
let resetSeq = "[0m"
let redColorSeq = "[31m"

// MARK: - ExtractOperation
enum ExtractOperationError: Error {
    case OutputPathIsNotDirectory
    case RenditionMissingData
    case CannotSaveImage
    case CannotCreatePDFDocument
    case InvalidMetadata(String)
    case UnsafePath(String)
}

struct ExtractOperation: Operation {

    // MARK: Properties
    let outputPath: String

    // MARK: Initialization
    init(path: String) {
        outputPath = (path as NSString).expandingTildeInPath
    }

    // MARK: Methods
    func read(catalog: AssetsCatalog) throws {
        try checkAndCreateFolder()
        // Keep successful exports and per-image failures separate in the manifest.
        // assetutil supplies named colors that imagesWithName does not enumerate.
        let metadata = try catalogMetadata(path: catalog.filePath)
        var exported: [[String: Any]] = []
        var skipped: [[String: Any]] = []
        var paths = Set<String>()
        for imageSet in catalog.imageSets {
            for namedImage in imageSet.namedImages {
                var relative = namedImage.acImageName
                if paths.contains(relative.lowercased()) {
                    let url = URL(fileURLWithPath: relative)
                    relative = String(relative.dropLast(url.pathExtension.count + 1))
                        + "~variant-\(paths.count)." + url.pathExtension
                }
                guard paths.insert(relative.lowercased()).inserted else {
                    throw ExtractOperationError.UnsafePath(relative)
                }
                do {
                    try extractNamedImage(namedImage: namedImage, relativePath: relative)
                } catch {
                    print("Extracting: \(relative) \(escapeSeq+boldSeq)\(escapeSeq+redColorSeq)FAILED\(escapeSeq+resetSeq) \(error)")
                    skipped.append([
                        "name": imageSet.name, "file": relative,
                        "renditionName": namedImage.renditionName(),
                        "reason": "export-failed", "error": String(describing: error)
                    ])
                    continue
                }
                var entry: [String: Any] = [
                    "name": imageSet.name, "file": relative,
                    "appearance": namedImage.acAppearance,
                    "idiom": namedImage.idiom().rawValue, "scale": namedImage.scale,
                    "renditionName": namedImage.renditionName(),
                    "templateMode": namedImage.templateRenderingMode.rawValue,
                    "isPDF": namedImage.acIsPDF,
                    "isAppIcon": namedImage.acIsAppStoreIcon,
                    "pixelWidth": namedImage.acPixelSize.width,
                    "pixelHeight": namedImage.acPixelSize.height,
                    "widthClass": namedImage.sizeClassHorizontal().rawValue,
                    "heightClass": namedImage.sizeClassVertical().rawValue,
                    "subtype": namedImage.subtype().rawValue,
                    "memoryClass": namedImage.memoryClass().rawValue,
                    "graphicsClass": namedImage.graphicsClass().rawValue,
                    "displayGamut": namedImage.renditionKey().themeDisplayGamut()
                ]
                if namedImage.hasAlignmentInformation {
                    let e = namedImage.alignmentEdgeInsets
                    entry["alignmentInsets"] = ["top": e.top, "bottom": e.bottom,
                                                 "left": e.left, "right": e.right]
                }
                if namedImage.hasSliceInformation,
                   let slice = namedImage._rendition().sliceInformation() {
                    let e = slice.edgeInsets
                    entry["slice"] = [
                        "type": slice.renditionType.rawValue,
                        "mode": namedImage.resizingMode.rawValue,
                        "insets": ["top": e.top, "bottom": e.bottom,
                                   "left": e.left, "right": e.right],
                        "width": slice.destinationRect.width,
                        "height": slice.destinationRect.height
                    ]
                }
                exported.append(entry)
            }
        }
        var manifest: [String: Any] = ["formatVersion": 1, "images": exported,
                                      "catalog": metadata]
        if !skipped.isEmpty { manifest["skippedImages"] = skipped }
        let data = try JSONSerialization.data(withJSONObject: manifest,
                                              options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: outputPath)
            .appendingPathComponent("asset-manifest.json"), options: .atomic)
        print("Exported \(exported.count) image renditions with appearance metadata.")
    }

    private func catalogMetadata(path: String) throws -> [[String: Any]] {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        task.arguments = ["assetutil", "--info", path]
        let output = Pipe()
        task.standardOutput = output
        task.standardError = FileHandle.standardError
        try task.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0,
              let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw ExtractOperationError.InvalidMetadata("assetutil --info failed")
        }
        return rows
    }

    // MARK: Private methods
    /**
     Checks if output folder exists nad create it if needed.

     - throws: Throws if output path is pointing to file, or it si not possible to create folder.
     */
    private func checkAndCreateFolder() throws {
        // Check if directory exists at given path and it is directory.
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: outputPath, isDirectory: &isDirectory)

        if exists {
            // Path exists, check if it's a directory
            if !isDirectory.boolValue {
                throw ExtractOperationError.OutputPathIsNotDirectory
            }
        } else {
            // Path doesn't exist, create directory
            try FileManager.default.createDirectory(atPath: outputPath, withIntermediateDirectories: true, attributes: nil)
        }
    }

    /**
     Extract image to file with recursive folder structure support.

     - parameter namedImage: Named image to save.
     - parameter imageSetName: Name of the image set (may contain path separators).
     */
    private func extractNamedImage(namedImage: CUINamedImage, relativePath: String) throws {
        let parts = relativePath.components(separatedBy: "/")
        guard !relativePath.hasPrefix("/"),
              !parts.contains(".."), !parts.contains("."), !parts.contains("") else {
            throw ExtractOperationError.UnsafePath(relativePath)
        }
        let destination = URL(fileURLWithPath: outputPath).appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try namedImage.acSaveAtPath(filePath: destination.path)
        print("Extracting: \(relativePath) \(escapeSeq+boldSeq)OK\(escapeSeq+resetSeq)")
    }
}

private extension CUINamedImage {
    /**
     Extract given image as PNG or PDF file.

     - parameter filePath: Path where file should be saved.

     - throws: Thorws if there is no image data.
     */
    func acSaveAtPath(filePath: String) throws {
        if self._rendition().pdfDocument() != nil {
            try self.acSavePDF(filePath: filePath)
        } else if self._rendition().unslicedImage() != nil {
            try self.acSaveImage(filePath: filePath)
        } else {
            throw ExtractOperationError.RenditionMissingData
        }
    }

    func acSaveImage(filePath: String) throws {
        // Check if we have image data
        guard let cgImage = self._rendition().unslicedImage()?.takeUnretainedValue() else {
            print("DEBUG: No unsliced image data available for \(filePath)")
            throw ExtractOperationError.CannotSaveImage
        }

        // Encode before touching disk so failed images leave no partial PNGs.
        let data = NSMutableData()
        guard let cgDestination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            print("DEBUG: Cannot create image destination for \(filePath)")
            throw ExtractOperationError.CannotSaveImage
        }

        CGImageDestinationAddImage(cgDestination, cgImage, nil)

        if !CGImageDestinationFinalize(cgDestination) {
            print("DEBUG: Cannot finalize image destination for \(filePath)")
            throw ExtractOperationError.CannotSaveImage
        }
        try (data as Data).write(to: URL(fileURLWithPath: filePath), options: .atomic)
    }

    func acSavePDF(filePath: String) throws {
        // Based on:
        // http://stackoverflow.com/questions/3780745/saving-a-pdf-document-to-disk-using-quartz

        guard let cgPDFDocument = self._rendition().pdfDocument()?.takeUnretainedValue() else {
            throw ExtractOperationError.CannotCreatePDFDocument
        }
        // Create the pdf context
        let cgPage = CGPDFDocument.page(cgPDFDocument)
        var cgPageRect = (cgPage as! CGPDFPage).getBoxRect(.mediaBox)
        let mutableData = NSMutableData()

        let cgDataConsumer = CGDataConsumer(data: mutableData)
        let cgPDFContext = CGContext(consumer: cgDataConsumer!, mediaBox: &cgPageRect, nil)
        defer {
            cgPDFContext!.closePDF()
        }

        if cgPDFDocument.numberOfPages > 0 {
            cgPDFContext!.beginPDFPage(nil)
            cgPDFContext!.drawPDFPage(cgPage as! CGPDFPage)
            cgPDFContext!.endPDFPage()
        } else {
            throw ExtractOperationError.CannotCreatePDFDocument
        }

        if !mutableData.write(toFile: filePath, atomically: true) {
            throw ExtractOperationError.CannotCreatePDFDocument
        }
    }
}
