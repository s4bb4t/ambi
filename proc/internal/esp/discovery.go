package esp

import (
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"sort"
	"syscall"
	"time"
)

const (
	firstPort = 7778
	lastPort  = 7785
)

// Discover probes the Ambi port range on local IPv4 broadcast networks.
func Discover() ([]string, error) {
	conn, err := net.ListenUDP("udp4", &net.UDPAddr{})
	if err != nil {
		return nil, err
	}
	defer func() { _ = conn.Close() }()

	raw, err := conn.SyscallConn()
	if err != nil {
		return nil, err
	}
	var optionErr error
	err = raw.Control(func(fd uintptr) {
		optionErr = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, syscall.SO_BROADCAST, 1)
	})
	if err != nil || optionErr != nil {
		return nil, errors.Join(err, optionErr)
	}
	broadcasts, err := broadcastAddresses()
	if err != nil {
		return nil, err
	}

	var buf [1201]byte
	found := make(map[string]bool)
	for requestID := 1; requestID <= 2; requestID++ {
		request := fmt.Appendf(nil, `{"v":1,"type":"layout.get","requestId":%d,"offset":0}`, requestID)
		for _, ip := range broadcasts {
			for port := firstPort; port <= lastPort; port++ {
				// Other interfaces can still succeed if one network is down.
				_, _ = conn.WriteToUDP(request, &net.UDPAddr{IP: ip, Port: port})
			}
		}
		if err := conn.SetReadDeadline(time.Now().Add(400 * time.Millisecond)); err != nil {
			return nil, err
		}
		for {
			n, peer, err := conn.ReadFromUDP(buf[:])
			if err != nil {
				if failure, ok := err.(net.Error); ok && failure.Timeout() {
					break
				}
				return nil, err
			}
			var page layoutPage
			if peer.Port >= firstPort && peer.Port <= lastPort && n <= 1200 &&
				json.Unmarshal(buf[:n], &page) == nil && page.Version == 1 && page.Type == "layout" &&
				page.RequestID == uint32(requestID) && page.Offset == 0 && page.Zones != nil {
				found[peer.String()] = true
			}
		}
	}

	targets := make([]string, 0, len(found))
	for target := range found {
		targets = append(targets, target)
	}
	sort.Strings(targets)
	return targets, nil
}

// broadcastAddresses returns directed broadcasts for active broadcast interfaces.
func broadcastAddresses() ([]net.IP, error) {
	interfaces, err := net.Interfaces()
	if err != nil {
		return nil, err
	}
	var broadcasts []net.IP
	for _, iface := range interfaces {
		if iface.Flags&(net.FlagUp|net.FlagBroadcast) != net.FlagUp|net.FlagBroadcast {
			continue
		}
		addresses, err := iface.Addrs()
		if err != nil {
			continue
		}
		for _, address := range addresses {
			network, ok := address.(*net.IPNet)
			if !ok || len(network.Mask) != net.IPv4len || network.IP.To4() == nil {
				continue
			}
			ip := network.IP.To4()
			broadcast := make(net.IP, net.IPv4len)
			for index := range broadcast {
				broadcast[index] = ip[index] | ^network.Mask[index]
			}
			broadcasts = append(broadcasts, broadcast)
		}
	}
	return broadcasts, nil
}
