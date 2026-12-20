// MatrixName.swift

/// Names people by what tells them apart at a glance.
nonisolated enum MatrixName {
    /// A display name as it is; a bare Matrix ID, which is what shows for an
    /// account without one, without its sign and its server.
    static func short(_ name: String) -> String {
        guard name.hasPrefix("@"), let colon = name.firstIndex(of: ":") else { return name }
        let local = name[name.index(after: name.startIndex)..<colon]
        return local.isEmpty ? name : String(local)
    }
}
