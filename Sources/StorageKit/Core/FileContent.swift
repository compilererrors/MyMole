import Darwin

package enum FileContent {
    /// The file's content is on this disk: a cloud file that isn't
    /// downloaded (iCloud Drive, File Provider) has only its name here, and
    /// reading it would fetch it. It is never listed, compared or counted.
    package static func isResident(_ st: stat) -> Bool { st.st_flags & UInt32(SF_DATALESS) == 0 }
}
