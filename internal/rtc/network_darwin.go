// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

//go:build darwin && !ios

package rtc

import (
	"context"
	"net"

	"golang.org/x/net/route"
	"golang.org/x/sys/unix"
)

func darwinIgnoredNetInterface(name string, flags net.Flags) bool {
	return ignoredInterfaceName(name) || flags&(net.FlagLoopback|net.FlagPointToPoint) != 0
}

func darwinIgnoredKernelInterface(name string, flags int) bool {
	return ignoredInterfaceName(name) || flags&(unix.IFF_LOOPBACK|unix.IFF_POINTOPOINT) != 0
}

func routeAddrIP(addrs []route.Addr, idx int) (net.IP, bool) {
	if idx < 0 || idx >= len(addrs) || addrs[idx] == nil {
		return nil, false
	}
	switch a := addrs[idx].(type) {
	case *route.Inet4Addr:
		return net.IP(a.IP[:]), true
	case *route.Inet6Addr:
		return net.IP(a.IP[:]), true
	default:
		return nil, false
	}
}

type darwinAddrFilter struct {
	known   map[int]bool
	seeded  bool
	byIndex func(int) (*net.Interface, error)
}

func newDarwinAddrFilter(list func() ([]net.Interface, error), byIndex func(int) (*net.Interface, error)) *darwinAddrFilter {
	f := &darwinAddrFilter{
		known:   map[int]bool{},
		byIndex: byIndex,
	}
	f.seed(list)
	return f
}

func (f *darwinAddrFilter) seed(list func() ([]net.Interface, error)) {
	if list == nil {
		return
	}
	ifaces, err := list()
	if err != nil {
		return
	}
	f.seeded = true
	for _, iface := range ifaces {
		f.known[iface.Index] = darwinIgnoredNetInterface(iface.Name, iface.Flags)
	}
}

func (f *darwinAddrFilter) interfaceIgnored(m *route.InterfaceAddrMessage) bool {
	if f.byIndex != nil && m.Index > 0 {
		if iface, err := f.byIndex(m.Index); err == nil && iface != nil {
			ignored := darwinIgnoredNetInterface(iface.Name, iface.Flags)
			f.known[m.Index] = ignored
			return ignored
		}
	}
	if ignored, ok := f.known[m.Index]; ok {
		return ignored
	}
	if len(m.Addrs) > unix.RTAX_IFP {
		if la, ok := m.Addrs[unix.RTAX_IFP].(*route.LinkAddr); ok && la.Name != "" {
			return ignoredInterfaceName(la.Name) || la.Name == "lo0"
		}
	}
	return f.seeded
}

func (f *darwinAddrFilter) handleMessage(msg route.Message) bool {
	switch m := msg.(type) {
	case *route.InterfaceMessage:
		if m.Index > 0 && m.Name != "" {
			f.known[m.Index] = darwinIgnoredKernelInterface(m.Name, m.Flags)
		}
		return false
	case *route.InterfaceAddrMessage:
		if m.Type != unix.RTM_NEWADDR && m.Type != unix.RTM_DELADDR {
			return false
		}
		if f.interfaceIgnored(m) {
			return false
		}
		if ip, ok := routeAddrIP(m.Addrs, unix.RTAX_IFA); ok && !ip.IsGlobalUnicast() {
			return false
		}
		return true
	default:
		return false
	}
}

func (f *darwinAddrFilter) handleRaw(raw []byte) bool {
	if len(raw) < 4 {
		return false
	}
	switch raw[3] {
	case unix.RTM_IFINFO, unix.RTM_IFINFO2, unix.RTM_NEWADDR, unix.RTM_DELADDR:
	default:
		return false
	}
	msgs, err := route.ParseRIB(route.RIBTypeInterface, raw)
	if err != nil || (len(msgs) == 0 && (raw[3] == unix.RTM_NEWADDR || raw[3] == unix.RTM_DELADDR)) {
		return raw[3] == unix.RTM_NEWADDR || raw[3] == unix.RTM_DELADDR
	}
	notify := false
	for _, msg := range msgs {
		if f.handleMessage(msg) {
			notify = true
		}
	}
	return notify
}

// Watch address changes directly in the helper, including the host process.
// Ignore neighbor, multicast, route-cache, link-local, loopback and virtual
// tunnel churn (such as utun/awdl) so unrelated interfaces never force an ICE
// restart on a healthy physical path.
func networkChanges(ctx context.Context) <-chan struct{} {
	filter := newDarwinAddrFilter(net.Interfaces, net.InterfaceByIndex)
	fd, err := unix.Socket(unix.AF_ROUTE, unix.SOCK_RAW, unix.AF_UNSPEC)
	if err != nil {
		return nil
	}
	unix.CloseOnExec(fd)
	if unix.SetsockoptTimeval(fd, unix.SOL_SOCKET, unix.SO_RCVTIMEO, &unix.Timeval{Sec: 1}) != nil {
		unix.Close(fd)
		return nil
	}
	filter.seed(net.Interfaces)
	changes := make(chan struct{}, 1)
	go func() {
		defer unix.Close(fd)
		buf := make([]byte, 4096)
		for ctx.Err() == nil {
			n, e := unix.Read(fd, buf)
			if e == unix.EAGAIN || e == unix.EINTR {
				continue
			}
			if e != nil {
				return
			}
			if filter.handleRaw(buf[:n]) {
				select {
				case changes <- struct{}{}:
				default:
				}
			}
		}
	}()
	return changes
}
