//
//  DebArchive.swift
//  RyukSign
//
//  Created by Ryuk
//

import Foundation

enum DebArchive {
	private static let _dataMembers: Set<String> = [
		"data.tar", "data.tar.lzma", "data.tar.gz", "data.tar.xz", "data.tar.bz2", "data.tar.zst"
	]

	static func extractData(from deb: URL, into directory: URL) async throws -> [URL] {
		try FileManager.default.createDirectoryIfNeeded(at: directory)

		let members = try await AR(with: deb).extract()
		let dataMembers = members.filter { _dataMembers.contains(_normalized($0.name)) }
		guard !dataMembers.isEmpty else {
			// Returning [] here used to fail silently: signing went
			// ahead without the tweak (or without ElleKit), and the
			// signed app then crashed or behaved as if nothing was
			// injected. Name the file and what was actually inside.
			let found = members.map(\.name).joined(separator: ", ")
			throw ARError.badArchive("\(deb.lastPathComponent): no data.tar member inside (found: \(found.isEmpty ? "nothing" : found)) — not a valid .deb package. Re-download it and try again.")
		}

		var roots: [URL] = []
		for member in dataMembers {
			var file = directory.appendingPathComponent(_normalized(member.name))
			try member.content.write(to: file)
			// Compressed members need two passes (decompress, then
			// untar); a plain data.tar untars in the first pass.
			for _ in 0..<2 {
				if (try? file.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
					break
				}
				try extractFile(at: &file)
			}
			roots.append(file)
		}
		return roots
	}

	/// Member-name spellings dpkg/GNU/BSD tools produce for the same
	/// file: `./data.tar.xz`, `data.tar.xz/`, plain `data.tar.xz`.
	private static func _normalized(_ raw: String) -> String {
		var name = raw.trimmingCharacters(in: .whitespaces)
		if name.hasPrefix("./") {
			name = String(name.dropFirst(2))
		}
		if name.count > 1, name.hasSuffix("/") {
			name = String(name.dropLast())
		}
		return name
	}
}
