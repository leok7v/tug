import Foundation

// @preconcurrency: Virtualization's types (VZVirtualMachineConfiguration, etc.)
// aren't Sendable, but we confine all VM use to `q` — silence the Swift 6
// non-Sendable-capture warnings rather than fight the framework's annotations.

@preconcurrency import Virtualization

// ARM64 Session

final class GuestSession: NSObject, Session, VZVirtualMachineDelegate, @unchecked Sendable {
    private let onOutput: @Sendable ([UInt8]) -> Void
    private let onExit: @Sendable (Int32) -> Void
    // .userInitiated so the QoS matches the thread that blocks on shutdown()
    // (applicationShouldTerminate waits on this queue's stop/semaphore — equal QoS
    // avoids a priority inversion).
    private let q = DispatchQueue(label: "tug.vz", qos: .userInitiated)
    private let inPipe = Pipe()          // host -> guest console
    private let outPipe = Pipe()         // guest -> host console
    private let stopped = DispatchSemaphore(value: 0)
    private var vm: VZVirtualMachine?
    private var socketDevice: VZVirtioSocketDevice?   // host->guest terminal resize
    private var lastCols = 0, lastRows = 0
    private var didShutdown = false

    init(onOutput: @escaping @Sendable ([UInt8]) -> Void,
         onExit:   @escaping @Sendable (Int32) -> Void) {
        self.onOutput = onOutput
        self.onExit = onExit
        super.init()
    }

    func start() {
        if let kernel = Bundle.main.url(forResource: "kernel-arm64", withExtension: "bin"),
           let initrd = Bundle.main.url(forResource: "initrd-arm64", withExtension: "cgz") {
            Guest.current = self
            q.async { [weak self] in
                if let self { self.boot(kernel, initrd) }
            }
        } else {
            onOutput(Array("[tug] error: arm64 payload missing\r\n".utf8))
        }
    }

    private func boot(_ kernel: URL, _ initrd: URL) {
        let cfg = VZVirtualMachineConfiguration()
        cfg.cpuCount = max(2, min(VZVirtualMachineConfiguration.maximumAllowedCPUCount,
                                  ProcessInfo.processInfo.processorCount))
        cfg.memorySize = 2 << 30          // 2 GiB

        let boot = VZLinuxBootLoader(kernelURL: kernel)
        boot.initialRamdiskURL = initrd
        boot.commandLine = "console=hvc0 panic=-1" + Knobs.beat
        cfg.bootLoader = boot

        let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
        serial.attachment = VZFileHandleSerialPortAttachment(
            fileHandleForReading: inPipe.fileHandleForReading,
            fileHandleForWriting: outPipe.fileHandleForWriting)
        cfg.serialPorts = [serial]
        cfg.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        cfg.socketDevices = [VZVirtioSocketDeviceConfiguration()]   // resize channel

        let net = VZVirtioNetworkDeviceConfiguration() // NAT (no special entitlement)
        net.attachment = VZNATNetworkDeviceAttachment()
        cfg.networkDevices = [net]
        if let diskPath = DiskStore.dataDiskPath(resource: "data-arm64",
                                                 filename: "tug-data-arm64.img"),
           let att = try? VZDiskImageStorageDeviceAttachment(
               url: URL(fileURLWithPath: diskPath), readOnly: false) {
            cfg.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: att)]
        } else {
            onOutput(Array("[tug] warning: arm64 data disk unavailable — apk won't persist\r\n".utf8))
        }
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] fh in
            let d = fh.availableData
            if !d.isEmpty { self?.onOutput([UInt8](d)) }
        }
        do {
            try cfg.validate()
            launch(cfg)
        } catch {
            onOutput(Array("[tug] vz config invalid: \(error)\r\n".utf8))
        }
    }

    private func launch(_ cfg: VZVirtualMachineConfiguration) {
        let vm = VZVirtualMachine(configuration: cfg, queue: q)
        vm.delegate = self
        self.vm = vm
        socketDevice = vm.socketDevices.first as? VZVirtioSocketDevice
        vm.start { result in
            if case .failure(let e) = result {
                self.onOutput(Array("[tug] vz start failed: \(e)\r\n".utf8))
            }
        }
        for d in [2.0, 4.0, 7.0] {
            q.asyncAfter(deadline: .now() + d) { [weak self] in
                if let s = self, s.lastCols > 0 { s.sendWinsize(s.lastCols, s.lastRows) }
            }
        }
    }

    func input(_ bytes: [UInt8]) {
        if !bytes.isEmpty { inPipe.fileHandleForWriting.write(Data(bytes)) }
    }

    func resize(cols: Int, rows: Int) {
        lastCols = cols; lastRows = rows
        sendWinsize(cols, rows)
    }

    private func sendWinsize(_ cols: Int, _ rows: Int) {
        q.async { [weak self] in
            self?.socketDevice?.connect(toPort: 5000) { result in
                if let conn = try? result.get() {
                    let msg = "\(cols) \(rows)\n"
                    _ = msg.withCString { text in
                        write(conn.fileDescriptor, text, strlen(text))
                    }
                    conn.close()
                }
            }
        }
    }

    func shutdown(timeout: TimeInterval) {
        if !didShutdown {
            didShutdown = true
            q.sync {
                if let vm, vm.canRequestStop { try? vm.requestStop() }
            }
            if stopped.wait(timeout: .now() + timeout) == .timedOut {
                q.sync { vm?.stop { _ in } }
                _ = stopped.wait(timeout: .now() + 2)
            }
        }
    }

    func guestDidStop(_ vm: VZVirtualMachine) { stopped.signal(); onExit(0) }

    func virtualMachine(_ vm: VZVirtualMachine, didStopWithError e: Error) {
        stopped.signal(); onExit(1)
    }

}

func makeGuestSession(_ arch: GuestArch,
                      onOutput: @escaping @Sendable ([UInt8]) -> Void,
                      onExit: @escaping @Sendable (Int32) -> Void) -> any Session {
    switch arch {
    case .riscv: return TugEngine(onOutput: onOutput, onExit: onExit)
    case .arm64: return GuestSession(onOutput: onOutput, onExit: onExit)
    }
}
