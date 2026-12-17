//go:build windows

package main

import (
	"bytes"
	"crypto/md5"
	"errors"
	"fmt"
	"math"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
	"golang.zx2c4.com/wireguard/windows/tunnel/winipcfg"

	"github.com/jojoky7/tek-vpn/core/tek"
)

// tunState is what setupTun changed, kept so it can be undone after a crash.
type tunState struct {
	Name               string   `json:"name"`
	UplinkLUID         uint64   `json:"uplinkLuid"`
	Gateway            string   `json:"gateway"`
	HostRoutes         []string `json:"hostRoutes"`
	DisabledWeakHostV4 bool     `json:"disabledWeakHostV4,omitempty"`
	DisabledWeakHostV6 bool     `json:"disabledWeakHostV6,omitempty"`
}

func isElevated() bool {
	return windows.GetCurrentProcessToken().IsElevated()
}

func tunName(requested string) string {
	if requested == "" {
		return "Tek"
	}
	return requested
}

// detectUplink finds the interface of the IPv4 default route with the best metric.
func detectUplink() (uplink, error) {
	rows, err := winipcfg.GetIPForwardTable2(windows.AF_INET)
	if err != nil {
		return uplink{}, err
	}
	best := uplink{}
	bestMetric := uint32(math.MaxUint32)
	for i := range rows {
		row := &rows[i]
		if row.DestinationPrefix.PrefixLength != 0 {
			continue
		}
		iface, err := row.InterfaceLUID.Interface()
		if err != nil || iface.OperStatus != winipcfg.IfOperStatusUp {
			continue
		}
		if iface.Type == winipcfg.IfTypeSoftwareLoopback || iface.Alias() == tunName("") {
			continue
		}
		ipif, err := row.InterfaceLUID.IPInterface(windows.AF_INET)
		if err != nil {
			continue
		}
		metric := row.Metric + ipif.Metric
		if metric < bestMetric {
			bestMetric = metric
			best = uplink{
				Name:    iface.Alias(),
				Index:   int(row.InterfaceIndex),
				Gateway: row.NextHop.Addr(),
				LUID:    uint64(row.InterfaceLUID),
			}
		}
	}
	if best.Name == "" {
		return uplink{}, errors.New("no default route")
	}
	best.Addr = interfaceIPv4(winipcfg.LUID(best.LUID))
	return best, nil
}

// interfaceIPv4 returns the interface's IPv4 address, preferring a routable
// one over a link-local one.
func interfaceIPv4(luid winipcfg.LUID) netip.Addr {
	rows, err := winipcfg.GetUnicastIPAddressTable(windows.AF_INET)
	if err != nil {
		return netip.Addr{}
	}
	var found netip.Addr
	for i := range rows {
		if rows[i].InterfaceLUID != luid {
			continue
		}
		ip := rows[i].Address.Addr()
		if !ip.Is4() {
			continue
		}
		if !ip.IsLinkLocalUnicast() {
			return ip
		}
		if !found.IsValid() {
			found = ip
		}
	}
	return found
}

// tunLUID finds the Wintun adapter Xray created. Xray derives the adapter
// GUID from the MD5 of its name, so the same derivation finds it.
func tunLUID(name string) (winipcfg.LUID, error) {
	id := md5.Sum([]byte(name))
	guid := (*windows.GUID)(unsafe.Pointer(&id[0]))
	var lastErr error
	for i := 0; i < 50; i++ {
		luid, err := winipcfg.LUIDFromGUID(guid)
		if err == nil {
			return luid, nil
		}
		lastErr = err
		time.Sleep(100 * time.Millisecond)
	}
	return 0, fmt.Errorf("tunnel adapter not found: %w", lastErr)
}

// adapterLUID finds the adapter Xray is running on and waits until Windows
// has brought up its IPv4 side: the adapter appears before that, and
// addresses and routes written too early are refused.
func adapterLUID(name string) (winipcfg.LUID, error) {
	var luid winipcfg.LUID
	if v, err := tek.Default.TunLUID(); err == nil {
		luid = winipcfg.LUID(v)
	} else {
		tek.Logs.Printf("warning", "adapter from Xray: %v; looking it up by name", err)
		if luid, err = tunLUID(name); err != nil {
			return 0, err
		}
	}
	var lastErr error
	for i := 0; i < 50; i++ {
		if _, err := luid.IPInterface(windows.AF_INET); err == nil {
			return luid, nil
		} else {
			lastErr = err
		}
		time.Sleep(100 * time.Millisecond)
	}
	return 0, fmt.Errorf("tunnel adapter has no IPv4 interface: %w", lastErr)
}

// retryNotFound repeats a network change that Windows refuses with "Element
// not found" while the adapter is still settling.
func retryNotFound(f func() error) error {
	var err error
	for i := 0; i < 20; i++ {
		if err = f(); !errors.Is(err, windows.ERROR_NOT_FOUND) {
			return err
		}
		time.Sleep(150 * time.Millisecond)
	}
	return err
}

// ipv6DisabledByRegistry reports whether Windows DisabledComponents turns
// IPv6 off on non-tunnel interfaces (bit 0x10, including 0xFF).
func ipv6DisabledByRegistry() bool {
	key, err := registry.OpenKey(registry.LOCAL_MACHINE, `SYSTEM\CurrentControlSet\Services\Tcpip6\Parameters`, registry.QUERY_VALUE)
	if err != nil {
		return false
	}
	defer key.Close()
	val, _, err := key.GetIntegerValue("DisabledComponents")
	return err == nil && val&0x10 != 0
}

var (
	firewallMu    sync.Mutex
	firewallReady bool
)

// ensureFirewallRules creates inbound and outbound allow rules in Windows
// Defender Firewall for tek-core.exe so that Public network profiles do not
// drop tunnel/proxy traffic. Runs once per elevated process lifetime.
func ensureFirewallRules() {
	firewallMu.Lock()
	defer firewallMu.Unlock()
	if firewallReady {
		return
	}
	exe, err := os.Executable()
	if err != nil || exe == "" {
		return
	}
	exe = filepath.Clean(exe)
	const (
		ruleIn  = "TEK VPN Core In"
		ruleOut = "TEK VPN Core Out"
	)
	if firewallRuleMatches(ruleIn, exe) && firewallRuleMatches(ruleOut, exe) {
		firewallReady = true
		return
	}
	// Replace any stale rules (e.g. after an update or move of the portable folder).
	_, _ = runNetsh("advfirewall", "firewall", "delete", "rule", "name="+ruleIn)
	_, _ = runNetsh("advfirewall", "firewall", "delete", "rule", "name="+ruleOut)
	errIn := addFirewallRule(ruleIn, "in", exe)
	errOut := addFirewallRule(ruleOut, "out", exe)
	if errIn != nil || errOut != nil {
		tek.Logs.Printf("warning", "windows firewall rules: in=%v out=%v", errIn, errOut)
		return
	}
	tek.Logs.Printf("info", "windows firewall rules configured for %s", exe)
	firewallReady = true
}

func firewallRuleMatches(name, exe string) bool {
	out, err := runNetsh("advfirewall", "firewall", "show", "rule", "name="+name, "verbose")
	if err != nil {
		return false
	}
	return strings.Contains(strings.ToLower(out), strings.ToLower(exe))
}

func addFirewallRule(name, dir, exe string) error {
	_, err := runNetsh(
		"advfirewall", "firewall", "add", "rule",
		"name="+name,
		"dir="+dir,
		"action=allow",
		"program="+exe,
		"enable=yes",
		"profile=any",
	)
	return err
}

func runNetsh(args ...string) (string, error) {
	sysDir, err := windows.GetSystemDirectory()
	if err != nil {
		return "", err
	}
	cmd := exec.Command(filepath.Join(sysDir, "netsh.exe"), args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	var out bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &out
	err = cmd.Run()
	return strings.TrimSpace(out.String()), err
}

func disableDNSRegistration(luid winipcfg.LUID) {
	guid, err := luid.GUID()
	if err != nil {
		return
	}
	if err := winipcfg.SetInterfaceDnsSettings(*guid, &winipcfg.DnsInterfaceSettings{
		Version: winipcfg.DnsInterfaceSettingsVersion1,
		Flags:   winipcfg.DnsInterfaceSettingsFlagRegistrationEnabled,
	}); err != nil && !errors.Is(err, windows.ERROR_PROC_NOT_FOUND) {
		tek.Logs.Printf("warning", "disable DNS registration: %v", err)
	}
}

var (
	dnsapiDLL             = windows.NewLazySystemDLL("dnsapi.dll")
	procFlushResolverCache = dnsapiDLL.NewProc("DnsFlushResolverCache")
)

func flushDNSCache() {
	if err := procFlushResolverCache.Find(); err != nil {
		return
	}
	_, _, _ = procFlushResolverCache.Call()
}

func setWeakHostSend(luid winipcfg.LUID, family winipcfg.AddressFamily, on bool) error {
	row, err := luid.IPInterface(family)
	if err != nil {
		return err
	}
	row.WeakHostSend = on
	if family == windows.AF_INET {
		row.SitePrefixLength = 0
	}
	return row.Set()
}

func guardUplink(up uplink, upLUID winipcfg.LUID, ipv6 bool, st *tunState) {
	families := []winipcfg.AddressFamily{windows.AF_INET}
	if ipv6 {
		families = append(families, windows.AF_INET6)
	}
	for _, family := range families {
		row, err := upLUID.IPInterface(family)
		if err != nil {
			continue
		}
		famName := "IPv4"
		if family == windows.AF_INET6 {
			famName = "IPv6"
		}
		if row.ForwardingEnabled {
			tek.Logs.Printf("warning", "forwarding is enabled on %s (%s) (Mobile Hotspot / ICS), which can interfere with TUN routing", up.Name, famName)
		}
		if row.WeakHostSend {
			if err := setWeakHostSend(upLUID, family, false); err != nil {
				tek.Logs.Printf("warning", "disable weak host send on %s (%s): %v", up.Name, famName, err)
			} else {
				if family == windows.AF_INET {
					st.DisabledWeakHostV4 = true
				} else {
					st.DisabledWeakHostV6 = true
				}
				tek.Logs.Printf("info", "disabled weak host send on %s (%s) while tunnel runs", up.Name, famName)
			}
		}
	}
}

func setupTun(name string, up uplink, servers []netip.Addr, opts tunOptions) (*tunState, error) {
	st := &tunState{Name: name, UplinkLUID: up.LUID, Gateway: up.Gateway.String()}
	upLUID := winipcfg.LUID(up.LUID)

	// Make sure Windows Firewall allows tek-core.exe before bringing the TUN up.
	ensureFirewallRules()

	// Guard against WeakHostSend on the uplink interface, which causes Windows
	// to ignore IP_UNICAST_IF bindings and loop/drop replies.
	ipv6Active := opts.IPv6 && !ipv6DisabledByRegistry()
	guardUplink(up, upLUID, ipv6Active, st)

	// Keep the servers themselves on the real connection.
	if up.Gateway.Is4() {
		for _, ip := range servers {
			if !ip.Is4() {
				continue
			}
			prefix := netip.PrefixFrom(ip, 32)
			err := upLUID.AddRoute(prefix, up.Gateway, 0)
			if err == nil {
				st.HostRoutes = append(st.HostRoutes, prefix.String())
			} else if !errors.Is(err, windows.ERROR_OBJECT_ALREADY_EXISTS) {
				tek.Logs.Printf("warning", "route to %s: %v", ip, err)
			}
		}
	}

	// From here on, every address Xray dials gets a host route like the
	// servers' (see bypass_windows.go).
	bypass.arm(up, servers)

	luid, err := adapterLUID(name)
	if err != nil {
		return st, err
	}
	address, err := netip.ParsePrefix(opts.Address)
	if err != nil {
		return st, err
	}
	dns, err := netip.ParseAddr(opts.DNS)
	if err != nil {
		return st, err
	}

	// A default route of its own that wins on metric (the interface metric
	// is set to 0 below), not the 0.0.0.0/1 + 128.0.0.0/1 pair: Windows
	// honours a socket bound to the real interface (IP_UNICAST_IF) only when
	// that interface's own default route can match, and the more specific
	// halves beat it. WireGuard and Xray-core route the same way.
	routes4 := []*winipcfg.RouteData{
		{Destination: netip.MustParsePrefix("0.0.0.0/0"), NextHop: netip.IPv4Unspecified()},
	}
	if err := retryNotFound(func() error { return luid.SetRoutesForFamily(windows.AF_INET, routes4) }); err != nil {
		return st, fmt.Errorf("set routes: %w", err)
	}
	if err := retryNotFound(func() error {
		return luid.SetIPAddressesForFamily(windows.AF_INET, []netip.Prefix{address})
	}); err != nil {
		return st, fmt.Errorf("set address: %w", err)
	}
	if err := retryNotFound(func() error { return tuneInterface(luid, windows.AF_INET, opts.MTU) }); err != nil {
		return st, fmt.Errorf("tune interface: %w", err)
	}
	if err := retryNotFound(func() error { return luid.SetDNS(windows.AF_INET, []netip.Addr{dns}, nil) }); err != nil {
		return st, fmt.Errorf("set dns: %w", err)
	}
	disableDNSRegistration(luid)

	if ipv6Active {
		// IPv6 is captured so it cannot leak past the tunnel; the routing
		// rules then refuse it quickly and apps fall back to IPv4.
		addr6 := netip.MustParsePrefix("fdfe:dcba:9876::1/126")
		routes6 := []*winipcfg.RouteData{
			{Destination: netip.MustParsePrefix("::/0"), NextHop: netip.IPv6Unspecified()},
		}
		if err := luid.SetRoutesForFamily(windows.AF_INET6, routes6); err != nil {
			tek.Logs.Printf("warning", "ipv6 routes: %v", err)
		}
		if err := luid.SetIPAddressesForFamily(windows.AF_INET6, []netip.Prefix{addr6}); err == nil {
			_ = tuneInterface(luid, windows.AF_INET6, opts.MTU)
		} else {
			tek.Logs.Printf("warning", "ipv6 address: %v", err)
		}
	}

	flushDNSCache()
	tek.Logs.Printf("info", "tunnel %s is up, %d server route(s)", name, len(st.HostRoutes))
	return st, nil
}

func tuneInterface(luid winipcfg.LUID, family winipcfg.AddressFamily, mtu int) error {
	ipif, err := luid.IPInterface(family)
	if err != nil {
		return err
	}
	ipif.RouterDiscoveryBehavior = winipcfg.RouterDiscoveryDisabled
	ipif.DadTransmits = 0
	ipif.ManagedAddressConfigurationSupported = false
	ipif.OtherStatefulConfigurationSupported = false
	ipif.UseAutomaticMetric = false
	ipif.Metric = 0
	if family == windows.AF_INET {
		ipif.SitePrefixLength = 0
	}
	if mtu > 0 {
		ipif.NLMTU = uint32(mtu)
	}
	return ipif.Set()
}

func teardownTun(st *tunState) {
	bypass.disarm()
	upLUID := winipcfg.LUID(st.UplinkLUID)
	if st.DisabledWeakHostV4 {
		_ = setWeakHostSend(upLUID, windows.AF_INET, true)
	}
	if st.DisabledWeakHostV6 {
		_ = setWeakHostSend(upLUID, windows.AF_INET6, true)
	}
	gateway, err := netip.ParseAddr(st.Gateway)
	if err == nil {
		for _, r := range st.HostRoutes {
			if prefix, err := netip.ParsePrefix(r); err == nil {
				_ = upLUID.DeleteRoute(prefix, gateway)
			}
		}
	}
	// Xray removes the adapter it created, and its routes go with it. An
	// adapter that survived a crash is reused next time, so clear it.
	id := md5.Sum([]byte(st.Name))
	guid := (*windows.GUID)(unsafe.Pointer(&id[0]))
	if luid, err := winipcfg.LUIDFromGUID(guid); err == nil {
		_ = luid.FlushRoutes(windows.AF_INET)
		_ = luid.FlushIPAddresses(windows.AF_INET)
		_ = luid.FlushRoutes(windows.AF_INET6)
		_ = luid.FlushIPAddresses(windows.AF_INET6)
		_ = luid.FlushDNS(windows.AF_INET)
		_ = luid.FlushDNS(windows.AF_INET6)
	}
	flushDNSCache()
}

func watchParent(pid int, onExit func()) {
	h, err := windows.OpenProcess(windows.SYNCHRONIZE, false, uint32(pid))
	if err != nil {
		onExit()
		return
	}
	defer windows.CloseHandle(h)
	_, _ = windows.WaitForSingleObject(h, windows.INFINITE)
	onExit()
}
