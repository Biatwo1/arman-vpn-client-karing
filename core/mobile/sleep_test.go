package mobile

import (
	"path/filepath"
	"strings"
	"testing"

	"github.com/armanlife/arman-vpn-client/core/internal/config"
)

func TestIOSTunnelMemoryLimits(t *testing.T) {
	sessions, cacheSize, limits := tunLimits("ios")
	if sessions != 192 || cacheSize != 1024 {
		t.Fatalf("iOS limits = %d sessions, %d DNS entries", sessions, cacheSize)
	}
	if !strings.Contains(limits, "tcp-buffer-size: 16384") ||
		!strings.Contains(limits, "task-stack-size: 32768") {
		t.Fatalf("iOS buffer limits = %q", limits)
	}
}

func TestStopWithoutCoreSucceeds(t *testing.T) {
	if !Stop() {
		t.Fatal("stopping an idle core failed")
	}
}

// The phone's proxy never sleeps: the setting is turned off on start,
// whatever the config said.
func TestPhoneNeverSleeps(t *testing.T) {
	path := filepath.Join(t.TempDir(), config.FileName)
	cfg := config.Default()
	if cfg.Proxy.IdleSleep == 0 {
		t.Fatal("the default sleeps; the phone turns it off")
	}
	if err := config.Save(path, cfg); err != nil {
		t.Fatal(err)
	}
	if err := neverSleep(path); err != nil {
		t.Fatal(err)
	}
	loaded, _, err := config.Load(path)
	if err != nil {
		t.Fatal(err)
	}
	if loaded.Proxy.IdleSleep != 0 {
		t.Fatalf("idle_sleep %v", loaded.Proxy.IdleSleep)
	}
}
