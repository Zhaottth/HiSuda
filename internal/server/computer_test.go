package server

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestSanitizeDesktopActionEventRedactsSecrets(t *testing.T) {
	ev := sanitizeDesktopActionEvent("type", 100, 200, 0, 0, "start", 7, "小助手")
	raw, err := json.Marshal(ev)
	if err != nil {
		t.Fatal(err)
	}
	s := string(raw)
	if ev.Kind != "type" || ev.Label != "正在输入文字" {
		t.Fatalf("unexpected type event: %+v", ev)
	}
	if ev.X != 0 || ev.Y != 0 {
		t.Fatalf("type event should not carry coordinates: %+v", ev)
	}
	if strings.Contains(s, "password") || strings.Contains(s, "secret") {
		t.Fatalf("unexpected secret leak in %s", s)
	}

	keyEv := sanitizeDesktopActionEvent("key", 0, 0, 0, 0, "start", 7, "")
	if keyEv.Kind != "key" || keyEv.Label != "正在按键" {
		t.Fatalf("unexpected key event: %+v", keyEv)
	}

	scrollEv := sanitizeDesktopActionEvent("down", 640, 360, 0, 0, "start", 7, "")
	if scrollEv.Kind != "scroll" || scrollEv.X != 640 || scrollEv.Y != 360 || scrollEv.Label != "正在滚动页面" {
		t.Fatalf("unexpected scroll event: %+v", scrollEv)
	}

	dragEv := sanitizeDesktopActionEvent("drag", 100, 200, 800, 600, "start", 7, "")
	if dragEv.Kind != "drag" || dragEv.X != 100 || dragEv.Y != 200 || dragEv.ToX != 800 || dragEv.ToY != 600 {
		t.Fatalf("unexpected drag event: %+v", dragEv)
	}
}

func TestPublishDesktopActionRoutesByDeviceAndEpoch(t *testing.T) {
	c := &customers{}
	subA := &desktopActionSub{device: "dev-1", epoch: 3, ch: make(chan DesktopActionEvent, 4)}
	subB := &desktopActionSub{device: "dev-1", epoch: 4, ch: make(chan DesktopActionEvent, 4)}
	subOther := &desktopActionSub{device: "dev-2", epoch: 3, ch: make(chan DesktopActionEvent, 4)}
	c.desktopActions.Store(subA, subA)
	c.desktopActions.Store(subB, subB)
	c.desktopActions.Store(subOther, subOther)

	ev := sanitizeDesktopActionEvent("click", 960, 540, 0, 0, "start", 3, "搭档")
	c.publishDesktopAction("dev-1", ev)

	select {
	case got := <-subA.ch:
		if got.Kind != "click" || got.X != 960 || got.Y != 540 {
			t.Fatalf("unexpected event: %+v", got)
		}
	default:
		t.Fatal("expected event on matching device+epoch subscriber")
	}
	select {
	case got := <-subB.ch:
		t.Fatalf("wrong epoch received event: %+v", got)
	default:
	}
	select {
	case got := <-subOther.ch:
		t.Fatalf("wrong device received event: %+v", got)
	default:
	}
}
