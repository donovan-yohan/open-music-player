// Package publicnet limits outbound connections for public media providers.
package publicnet

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"time"
)

var errUnreachable = errors.New("public origin unavailable")

// DialHTTPS connects directly to an approved DNS answer, never resolving the name
// a second time. The caller still performs TLS with the original host name.
func DialHTTPS(ctx context.Context, host string) (net.Conn, error) {
	addresses, err := net.DefaultResolver.LookupNetIP(ctx, "ip", host)
	if err != nil {
		return nil, errUnreachable
	}
	dialer := net.Dialer{Timeout: 2 * time.Second}
	for _, addr := range addresses {
		addr = addr.Unmap()
		if !Routable(addr) {
			continue
		}
		if connection, err := dialer.DialContext(ctx, "tcp", net.JoinHostPort(addr.String(), "443")); err == nil {
			return connection, nil
		}
	}
	return nil, errUnreachable
}

func Routable(ip netip.Addr) bool {
	ip = ip.Unmap()
	if !ip.IsGlobalUnicast() || ip.IsPrivate() || (ip.Is6() && !globalIPv6.Contains(ip)) {
		return false
	}
	for _, prefix := range reserved {
		if prefix.Contains(ip) {
			return false
		}
	}
	return true
}

var (
	globalIPv6 = netip.MustParsePrefix("2000::/3")
	// IsGlobalUnicast includes shared, benchmark, documentation and transition
	// ranges. Never dial one of those from a public-origin DNS result.
	reserved = []netip.Prefix{
		netip.MustParsePrefix("0.0.0.0/8"), netip.MustParsePrefix("100.64.0.0/10"),
		netip.MustParsePrefix("168.63.129.16/32"), // Azure platform address
		netip.MustParsePrefix("192.0.0.0/24"), netip.MustParsePrefix("192.0.2.0/24"),
		netip.MustParsePrefix("198.18.0.0/15"), netip.MustParsePrefix("198.51.100.0/24"),
		netip.MustParsePrefix("203.0.113.0/24"), netip.MustParsePrefix("240.0.0.0/4"),
		netip.MustParsePrefix("2001::/23"), netip.MustParsePrefix("2001:db8::/32"),
		netip.MustParsePrefix("2002::/16"), netip.MustParsePrefix("3fff::/20"),
	}
)
