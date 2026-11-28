//
//  FolderZipper.swift
//  RelayPonyKit
//
//  The sending side of a folder (PROTOCOL_v3 section 12.1): the system zipper, through
//  NSFileCoordinator's `.forUploading` read, turns a folder into one zip. The zip is moved into
//  its own folder under `directory` so it keeps the name `<Folder>.zip`, which is the name the
//  receiver sees. The caller deletes it when the send is over.
//

import Foundation

public enum FolderZipper {

    /// The archive's file name for a folder called `folderName`.
    public static func archiveName(for folderName: String) -> String {
        FileNames.sanitize(folderName, fallback: "Folder") + ".zip"
    }

    /// Zips `folder` and returns the zip's URL inside a fresh subfolder of `directory`.
    public static func zip(folder: URL, into directory: URL) throws -> URL {
        let fm = FileManager.default
        let holder = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: holder, withIntermediateDirectories: true)
        let out = holder.appendingPathComponent(archiveName(for: folder.lastPathComponent))

        var coordinatorError: NSError?
        var moveError: Error?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &coordinatorError) { zipURL in
            do {
                // The temporary zip is only valid inside this block.
                do {
                    try fm.moveItem(at: zipURL, to: out)
                } catch {
                    try fm.copyItem(at: zipURL, to: out)
                }
            } catch {
                moveError = error
            }
        }
        if let error = coordinatorError ?? moveError {
            try? fm.removeItem(at: holder)
            throw error
        }
        return out
    }

    /// Total bytes of the regular files under `folder`, how many entries the zip will hold (the
    /// folder itself included) and how many of them are files, for the checks before zipping.
    /// Symbolic links are not followed.
    public static func measure(folder: URL) -> (bytes: Int64, entries: Int, files: Int) {
        let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey]
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else {
            return (0, 0, 0)
        }
        var bytes: Int64 = 0
        var entries = 1
        var files = 0
        for case let url as URL in walker {
            entries += 1
            if let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true {
                bytes += Int64(values.fileSize ?? 0)
                files += 1
            }
        }
        return (bytes, entries, files)
    }
}
