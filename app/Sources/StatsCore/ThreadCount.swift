import Darwin

/// #3124: the threads of all processes, as the kernel counts them; needs no rights, unlike the count of one program.
public enum ThreadCount {
    public static func read() -> Int? {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var set = processor_set_name_t()
        guard processor_set_default(host, &set) == KERN_SUCCESS else { return nil }
        defer { mach_port_deallocate(mach_task_self_, set) }
        var info = processor_set_load_info()
        var size = mach_msg_type_number_t(MemoryLayout<processor_set_load_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { processor_set_statistics(set, PROCESSOR_SET_LOAD_INFO, $0, &size) }
        }
        return result == KERN_SUCCESS && info.thread_count > 0 ? Int(info.thread_count) : nil
    }
}

/// #3238: the open files of the whole Mac, as the kernel counts them; no program is asked, and it needs no rights.
public enum OpenFileCount {
    public static func read() -> Int? {
        var count: Int32 = 0, size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.num_files", &count, &size, nil, 0) == 0, size == MemoryLayout<Int32>.size, count > 0 else { return nil }
        return Int(count)
    }
}
