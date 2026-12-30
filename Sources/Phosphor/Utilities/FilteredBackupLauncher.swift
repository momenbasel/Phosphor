import Foundation

/// Runs pymobiledevice3 so that a filtered backup is not refused for lack of
/// disk space.
///
/// iOS compares the Mac's free space with the size of a complete backup before
/// sending anything. A filtered backup stores a small part of it, so that check
/// refuses exports that would fit easily. The launcher answers it with a fixed
/// large number. Callers must watch the real free space themselves.
enum FilteredBackupLauncher {

    /// Changes the package in memory only; installed files stay untouched. It also
    /// prints progress, which recent versions show only in a terminal.
    static let script = """
    import sys
    sys.path[:] = [p for p in sys.path if p]
    sys.argv[0] = "pymobiledevice3"
    import inspect
    from pymobiledevice3.__main__ import main
    from pymobiledevice3.services.device_link import DeviceLink
    FREE = 1 << 43
    if inspect.iscoroutinefunction(DeviceLink.get_free_disk_space):
        async def report(self, message):
            self._reported_free_space = FREE
            await self.status_response(0, status_dict=FREE)
    else:
        def report(self, message):
            self._reported_free_space = FREE
            self.status_response(0, status_dict=FREE)
    DeviceLink.get_free_disk_space = report
    receive = DeviceLink.dl_loop
    def dl_loop(self, progress_callback=None):
        last = -1
        def progress(value):
            nonlocal last
            if int(value) != last:
                last = int(value)
                print(f"{last}%", flush=True)
            if progress_callback is not None:
                progress_callback(value)
        return receive(self, progress)
    DeviceLink.dl_loop = dl_loop
    sys.exit(main())
    """

    /// Python that runs a console script such as ~/.local/bin/pymobiledevice3.
    static func interpreter(ofScript path: String) -> String? {
        let fm = FileManager.default
        if let handle = FileHandle(forReadingAtPath: path) {
            defer { try? handle.close() }
            if let data = try? handle.read(upToCount: 4096),
               let python = interpreter(inHeader: String(decoding: data, as: UTF8.self)),
               fm.isExecutableFile(atPath: python) {
                return python
            }
        }
        // pipx links to a script inside the virtual environment, next to its Python.
        let bin = URL(fileURLWithPath: path).resolvingSymlinksInPath().deletingLastPathComponent()
        let environment = bin.deletingLastPathComponent().appendingPathComponent("pyvenv.cfg")
        guard fm.fileExists(atPath: environment.path) else { return nil }
        return ["python3", "python"]
            .map { bin.appendingPathComponent($0).path }
            .first(where: fm.isExecutableFile(atPath:))
    }

    static func interpreter(inHeader header: String) -> String? {
        let lines = header.components(separatedBy: "\n")
        guard let first = lines.first, first.hasPrefix("#!") else { return nil }
        let shebang = first.dropFirst(2).trimmingCharacters(in: .whitespaces)
        if (shebang as NSString).lastPathComponent.hasPrefix("python") { return shebang }

        // When the path is long or contains spaces, as in "Application Support",
        // installers write "#!/bin/sh" and then '''exec' <python> "$0" "$@".
        // pip puts the path in double quotes, uv in single quotes.
        let marker = "'''exec' "
        guard shebang == "/bin/sh", lines.count > 1, lines[1].hasPrefix(marker) else { return nil }
        let command = lines[1].dropFirst(marker.count)
        let path: Substring
        if let quote = command.first, quote == "\"" || quote == "'" {
            path = command.dropFirst().prefix { $0 != quote }
        } else {
            path = command.prefix { $0 != " " }
        }
        return path.isEmpty ? nil : String(path)
    }
}
