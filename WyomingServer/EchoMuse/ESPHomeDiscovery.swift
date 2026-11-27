import Darwin
import dnssd
import Foundation
import Network
import WyomingKit

/// Each satellite has its own Bonjour hostname and service instance. The A records
/// still resolve to this Mac, where the satellite's TCP listener is bound.
@MainActor
final class ESPHomeDiscovery {
    private let configuration: ESPHomeSatelliteConfiguration
    private let log: (LogEntry.Level, String) -> Void
    private let monitor = NWPathMonitor()
    private var publishedAddresses: [LocalAddresses.Entry]?
    private var addressRegistration: DNSServiceRef?
    private var serviceRegistration: DNSServiceRef?
    private var active = false

    init(configuration: ESPHomeSatelliteConfiguration, log: @escaping (LogEntry.Level, String) -> Void) {
        self.configuration = configuration
        self.log = log
    }

    func start() {
        active = true
        monitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in self?.publish() }
        }
        monitor.start(queue: .main)
        publish()
    }

    func stop() {
        active = false
        monitor.cancel()
        removeRecords()
    }

    private func publish() {
        guard active else { return }
        let addresses = LocalAddresses.current().filter { entry in
            guard let bytes = NetworkAddressPolicy.parse(entry.address) else { return false }
            return NetworkAddressPolicy().allows(addressBytes: bytes)
        }
        guard addresses != publishedAddresses else { return }
        removeRecords()
        publishedAddresses = addresses
        guard !addresses.isEmpty else {
            log(.warning, "ESPHome Bonjour is waiting for a local IPv4 address")
            return
        }
        do {
            try register(addresses)
        } catch {
            removeRecords()
            log(.warning, error.localizedDescription)
        }
    }

    private func register(_ addresses: [LocalAddresses.Entry]) throws {
        let host = configuration.nodeName + ".local."
        let context = Unmanaged.passUnretained(self).toOpaque()
        try check(DNSServiceCreateConnection(&addressRegistration))
        guard let addressRegistration else { throw EchoMuseFailure("Unable to register ESPHome addresses") }
        for entry in addresses {
            guard let bytes = NetworkAddressPolicy.parse(entry.address),
                  let interfaceIndex = entry.interface.withCString({ if_nametoindex($0) }).nonzero else { continue }
            var record: DNSRecordRef?
            let result = bytes.withUnsafeBytes { buffer in
                DNSServiceRegisterRecord(addressRegistration, &record, DNSServiceFlags(kDNSServiceFlagsShared),
                                         interfaceIndex, host, UInt16(kDNSServiceType_A), UInt16(kDNSServiceClass_IN),
                                         UInt16(buffer.count), buffer.baseAddress, 120, { _, _, _, error, context in
                    guard error != kDNSServiceErr_NoError, let context else { return }
                    MainActor.assumeIsolated {
                        let discovery = Unmanaged<ESPHomeDiscovery>.fromOpaque(context).takeUnretainedValue()
                        discovery.log(.warning, "ESPHome Bonjour hostname registration failed (\(error))")
                    }
                }, context)
            }
            try check(result)
        }
        try check(DNSServiceSetDispatchQueue(addressRegistration, .main))

        let properties = [
            "mac": configuration.mac.replacingOccurrences(of: ":", with: ""),
            "friendly_name": configuration.displayName,
            "version": ESPHomeConnection.version,
            "network": "wifi",
            "platform": "EchoMuse",
            "board": "echo-dot",
        ]
        let txt = NetService.data(fromTXTRecord: properties.mapValues { Data($0.utf8) })
        let status = txt.withUnsafeBytes { buffer in
            DNSServiceRegister(&serviceRegistration, DNSServiceFlags(kDNSServiceFlagsNoAutoRename), 0,
                               configuration.nodeName, "_esphomelib._tcp", "local.", host, configuration.port.bigEndian,
                               UInt16(buffer.count), buffer.baseAddress, { _, _, error, _, _, _, context in
                guard let context else { return }
                MainActor.assumeIsolated {
                    let discovery = Unmanaged<ESPHomeDiscovery>.fromOpaque(context).takeUnretainedValue()
                    if error == kDNSServiceErr_NoError {
                        discovery.log(.info, "ESPHome satellite advertised as \(discovery.configuration.nodeName).local")
                    } else {
                        discovery.log(.warning, "ESPHome Bonjour service registration failed (\(error))")
                    }
                }
            }, context)
        }
        try check(status)
        guard let serviceRegistration else { throw EchoMuseFailure("Unable to advertise ESPHome satellite") }
        try check(DNSServiceSetDispatchQueue(serviceRegistration, .main))
    }

    private func removeRecords() {
        if let serviceRegistration { DNSServiceRefDeallocate(serviceRegistration) }
        if let addressRegistration { DNSServiceRefDeallocate(addressRegistration) }
        serviceRegistration = nil
        addressRegistration = nil
    }

    private func check(_ result: DNSServiceErrorType) throws {
        guard result == kDNSServiceErr_NoError else {
            throw EchoMuseFailure("ESPHome Bonjour registration failed (\(result))")
        }
    }
}

private extension UInt32 {
    var nonzero: UInt32? { self == 0 ? nil : self }
}
