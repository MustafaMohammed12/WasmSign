//
//  SwiftAR.swift
//  SwiftAR
//
//  Created by nekohaxx on 8/18/24.
//

import Foundation

/// Minimal `ar` archive reader, used for `.deb` packages.
///
/// Understands the three name encodings real-world tools produce:
/// - System V / GNU short names, optionally `/`-terminated
///   (`data.tar.xz/`), which is what `dpkg-deb` and GNU `ar` write.
/// - BSD long names (`#1/<length>` in the name field, the real name
///   stored at the start of the member body), which is what macOS
///   `ar`/`libtool`/`strip` write when they rewrite an archive.
/// - GNU long names (a `//` string-table member plus `/<offset>`
///   name fields).
///
/// Symbol-table members (`/`, `__.SYMDEF`, `__.SYMDEF SORTED`) and
/// the GNU string table are consumed, not returned.
class AR: NSObject {
	private var _data: Data
	private let _fileName: String

	init(with url: URL) throws {
		self._data = try Data(contentsOf: url)
		self._fileName = url.lastPathComponent
		super.init()
	}

	func extract() async throws -> [ARFileModel] {
		guard _data.count >= 8 else {
			throw ARError.badArchive("\(_fileName): file is only \(_data.count) bytes — not a .deb package, or the download was truncated.")
		}
		let magic = [UInt8](_data.subdata(in: 0..<8))
		if magic == [0x21, 0x3c, 0x74, 0x68, 0x69, 0x6e, 0x3e, 0x0a] { // "!<thin>\n"
			throw ARError.badArchive("\(_fileName): this is a thin ar archive — its members are not embedded in the file, so it cannot be used as a .deb.")
		}
		guard magic == [0x21, 0x3c, 0x61, 0x72, 0x63, 0x68, 0x3e, 0x0a] else { // "!<arch>\n"
			throw ARError.badArchive("\(_fileName): not a .deb package (missing ar header) — the file may be corrupted, truncated, or a web page saved instead of the package.")
		}

		let data = _data.subdata(in: 8..<_data.endIndex)

		var offset = 0
		var files: [ARFileModel] = []
		var stringTable: Data?
		while offset < data.count {
			// Tolerate trailing padding some tools append.
			let remaining = data.subdata(in: offset..<data.count)
			if remaining.count < 60 {
				if remaining.allSatisfy({ $0 == 0x0a || $0 == 0x20 || $0 == 0x00 }) {
					break
				}
				throw ARError.badArchive("\(_fileName): truncated member header at offset \(offset + 8) — the .deb is corrupted or incomplete.")
			}

			let member = try _getFileInfo(data, offset, stringTable: stringTable)
			// Advance by the declared member size, padded to an even
			// boundary. `member.declaredSize` includes any BSD name
			// bytes stored in the body.
			offset += 60 + member.declaredSize
			offset += offset % 2

			if member.isStringTable {
				stringTable = member.file.content
				continue
			}
			if member.isSymbolTable {
				continue
			}
			files.append(member.file)
		}
		return files
	}

	private struct _Member {
		var file: ARFileModel
		var declaredSize: Int
		var isStringTable: Bool
		var isSymbolTable: Bool
	}

	private func _getFileInfo(_ data: Data, _ offset: Int, stringTable: Data?) throws -> _Member {
		guard offset >= 0, offset + 60 <= data.count else {
			throw ARError.badArchive("\(_fileName): truncated member header at offset \(offset + 8) — the .deb is corrupted or incomplete.")
		}
		let header = data.subdata(in: offset..<offset + 60)
		guard header[58] == 0x60, header[59] == 0x0a else { // "`\n"
			throw ARError.badArchive("\(_fileName): invalid member header at offset \(offset + 8) — the .deb is corrupted.")
		}

		let rawName = _field(header, 0, 16)
		guard let declaredSize = Int(_field(header, 48, 10)), declaredSize >= 0 else {
			throw ARError.badArchive("\(_fileName): invalid member size at offset \(offset + 8) — the .deb is corrupted.")
		}
		let bodyStart = offset + 60
		guard bodyStart + declaredSize <= data.count else {
			throw ARError.badArchive("\(_fileName): member '\(rawName)' declares \(declaredSize) bytes but only \(data.count - bodyStart) remain — the .deb is truncated or corrupted. Re-download it and try again.")
		}
		var content = data.subdata(in: bodyStart..<bodyStart + declaredSize)

		var name = rawName
		var isStringTable = false
		var isSymbolTable = false

		if rawName == "//" {
			// GNU long-name string table.
			isStringTable = true
			name = "//"
		} else if rawName == "/" || rawName.hasPrefix("__.SYMDEF") {
			isSymbolTable = true
		} else if rawName.hasPrefix("#1/") {
			// BSD long name: first N body bytes are the name (some
			// tools NUL-pad it), the rest is the real content.
			guard let nameLength = Int(rawName.dropFirst(3)),
			      nameLength >= 0, nameLength <= declaredSize else {
				throw ARError.badArchive("\(_fileName): invalid BSD member name '\(rawName)' — the .deb is corrupted.")
			}
			let nameBytes = content.prefix(nameLength)
			name = String(bytes: nameBytes.prefix(while: { $0 != 0 }), encoding: .utf8)?
				.trimmingCharacters(in: .whitespaces) ?? ""
			content = content.dropFirst(nameLength)
			if name.hasPrefix("__.SYMDEF") {
				isSymbolTable = true
			}
		} else if rawName.hasPrefix("/"), let tableOffset = Int(rawName.dropFirst()) {
			// GNU long name: offset into the `//` string table,
			// terminated by "/\n", "\n" or NUL.
			guard let stringTable, tableOffset >= 0, tableOffset < stringTable.count else {
				throw ARError.badArchive("\(_fileName): member name '\(rawName)' has no string table — the .deb is corrupted.")
			}
			let tail = stringTable.subdata(in: tableOffset..<stringTable.count)
			let end = tail.firstIndex(where: { $0 == 0x0a || $0 == 0x00 }) ?? tail.endIndex
			name = String(bytes: tail[..<end], encoding: .utf8) ?? ""
			if name.hasSuffix("/") {
				name = String(name.dropLast())
			}
		}

		// Normalize the spellings dpkg/GNU tools produce.
		if name.hasPrefix("./") {
			name = String(name.dropFirst(2))
		}
		if name.count > 1, name.hasSuffix("/") {
			name = String(name.dropLast())
		}
		guard isStringTable || isSymbolTable || !name.isEmpty else {
			throw ARError.badArchive("\(_fileName): member with an empty name at offset \(offset + 8) — the .deb is corrupted.")
		}

		let file = ARFileModel(
			name: name,
			modificationDate: Date(timeIntervalSince1970: Double(_field(header, 16, 12)) ?? 0),
			ownerId: Int(_field(header, 28, 6)) ?? 0,
			groupId: Int(_field(header, 34, 6)) ?? 0,
			mode: Int(_field(header, 40, 8)) ?? 0,
			size: content.count,
			content: content
		)
		return _Member(
			file: file,
			declaredSize: declaredSize,
			isStringTable: isStringTable,
			isSymbolTable: isSymbolTable
		)
	}

	/// One space-padded ASCII header field, trimmed.
	private func _field(_ header: Data, _ start: Int, _ length: Int) -> String {
		let bytes = header.subdata(in: start..<start + length)
		return String(bytes: bytes, encoding: .ascii)?
			.trimmingCharacters(in: .whitespaces) ?? ""
	}
}

enum ARError: Error, LocalizedError {
	case badArchive(String)

	var errorDescription: String? {
		switch self {
		case .badArchive(let message):
			return message
		}
	}
}
