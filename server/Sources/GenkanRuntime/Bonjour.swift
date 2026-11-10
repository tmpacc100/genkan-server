import dnssd
import Foundation

/// Advertises the owner API as `_genkan._tcp` so the apps can find this server on the home network
/// without typing an address. The registration lives as long as the returned reference.
public final class BonjourAdvert: @unchecked Sendable {
    private var ref: DNSServiceRef?

    public init?(name: String, port: Int) {
        var r: DNSServiceRef?
        let err = DNSServiceRegister(&r, 0, 0, name, "_genkan._tcp", nil, nil, UInt16(port).bigEndian, 0, nil, nil, nil)
        guard err == kDNSServiceErr_NoError, let r else { return nil }
        // mDNSResponder completes the registration only while someone reads its replies.
        guard DNSServiceSetDispatchQueue(r, DispatchQueue(label: "genkan.bonjour")) == kDNSServiceErr_NoError else {
            DNSServiceRefDeallocate(r)
            return nil
        }
        ref = r
    }

    deinit { if let ref { DNSServiceRefDeallocate(ref) } }
}
