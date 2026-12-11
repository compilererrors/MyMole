import Darwin
import Foundation
import Synchronization
import UniformTypeIdentifiers

package enum FilePackage {
    /// Folders that are one thing, not a place to look inside.
    private static let packages: Set<String> = [
        "app", "bundle", "framework", "plugin", "kext", "xcodeproj", "xcworkspace", "playground", "xcarchive",
        "photoslibrary", "musiclibrary", "tvlibrary", "imovielibrary", "fcpbundle", "logicx", "band", "aplibrary",
        "sparsebundle", "rtfd", "pages", "numbers", "key", "lproj", "pkg", "mpkg", "download",
        "appex", "xpc", "dsym", "prefpane", "saver", "qlgenerator", "mdimporter", "component", "vst", "vst3",
        "systemextension", "dext", "workflow", "docarchive", "lrdata", "lrlibrary", "photolibrary",
    ]
    /// Whether the folder at `path` is one thing: by the extensions above
    /// first, then as macOS sees it, a type declared as a package by any
    /// installed app or a folder with its bundle bit set.
    package static func isPackage(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        if packages.contains(ext) { return true }
        if !ext.isEmpty, packageType(ext) { return true }
        return hasBundleBit(path)
    }

    private static let packageTypes = Mutex<[String: Bool]>([:])

    /// Asked of Launch Services once per extension.
    private static func packageType(_ ext: String) -> Bool {
        if let known = packageTypes.withLock({ $0[ext] }) { return known }
        let package = UTType(filenameExtension: ext, conformingTo: .directory)?.conforms(to: .package) == true
        packageTypes.withLock { $0[ext] = package }
        return package
    }

    /// The Finder's "has bundle" flag in a folder's Finder info, without
    /// following a link.
    private static func hasBundleBit(_ path: String) -> Bool {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_FNDRINFO)
        var buffer = [UInt8](repeating: 0, count: 4 + 32)
        let ok = buffer.withUnsafeMutableBytes { getattrlist(path, &request, $0.baseAddress, $0.count, UInt32(FSOPT_NOFOLLOW)) == 0 }
        // Folder info: a rectangle, then the flags, big-endian; kHasBundle is 0x2000.
        return ok && (UInt16(buffer[12]) << 8 | UInt16(buffer[13])) & 0x2000 != 0
    }
}
