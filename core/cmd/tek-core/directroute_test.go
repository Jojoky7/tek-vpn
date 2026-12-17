package main

import (
	"net/netip"
	"testing"
)

func TestNeedsDirectRoute(t *testing.T) {
	cases := []struct {
		ip   string
		want bool
	}{
		{"77.88.8.8", true},
		{"1.1.1.1", true},
		{"127.0.0.1", false},
		{"10.0.0.1", false},
		{"172.19.0.1", false},
		{"192.168.1.1", false},
		{"169.254.1.1", false},
		{"100.64.0.1", false},
		{"224.0.0.1", false},
		{"255.255.255.255", false},
		{"0.0.0.0", false},
		{"2001:4860:4860::8888", false},
	}
	for _, tc := range cases {
		if got := needsDirectRoute(netip.MustParseAddr(tc.ip)); got != tc.want {
			t.Errorf("needsDirectRoute(%s) = %v, want %v", tc.ip, got, tc.want)
		}
	}
}
