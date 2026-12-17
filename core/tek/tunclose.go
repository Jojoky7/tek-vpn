//go:build !android

package tek

import (
	"context"
	"reflect"
	"unsafe"

	"github.com/xtls/xray-core/core"
	"github.com/xtls/xray-core/features/inbound"
	"github.com/xtls/xray-core/proxy"
	xtun "github.com/xtls/xray-core/proxy/tun"
)

// tunInbounds lists the tun inbounds of an instance. Call it before the
// instance is closed: closing forgets the handlers.
func tunInbounds(inst *core.Instance) []*xtun.Handler {
	m, ok := inst.GetFeature(inbound.ManagerType()).(inbound.Manager)
	if !ok || m == nil {
		return nil
	}
	var out []*xtun.Handler
	for _, h := range m.ListHandlers(context.Background()) {
		g, ok := h.(interface{ GetInbound() proxy.Inbound })
		if !ok {
			continue
		}
		if t, ok := g.GetInbound().(*xtun.Handler); ok && t != nil {
			out = append(out, t)
		}
	}
	return out
}

// closeTun closes a tun inbound handler if Xray's own Close left it open.
// Since Xray 26.4+ xtun.Handler implements Close() itself and AlwaysOnInboundHandler
// calls it during instance shutdown, calling Close() here is an idempotent safety net.
func closeTun(h *xtun.Handler) {
	if h == nil {
		return
	}
	_ = h.Close()
}

// private reads an unexported field of the struct a pointer points to.
func private(ptr reflect.Value, name string) any {
	if ptr.Kind() != reflect.Pointer || ptr.IsNil() || ptr.Elem().Kind() != reflect.Struct {
		return nil
	}
	f := ptr.Elem().FieldByName(name)
	if !f.IsValid() {
		return nil
	}
	return reflect.NewAt(f.Type(), unsafe.Pointer(f.UnsafeAddr())).Elem().Interface()
}
