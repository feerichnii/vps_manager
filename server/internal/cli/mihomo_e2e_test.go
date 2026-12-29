package cli

import (
	"os"
	"path/filepath"
	"testing"
)

// Smoke e2e with a real mihomo binary pinned by digest in CI. Uses fake systemctl/user tooling from newInstallEnv.
func TestInstallApplyWithRealMihomo(t *testing.T) {
	real := os.Getenv("REAL_MIHOMO_BIN")
	if real == "" {
		t.Skip("set REAL_MIHOMO_BIN to run real-mihomo e2e")
	}
	if _, err := os.Stat(real); err != nil {
		t.Fatalf("REAL_MIHOMO_BIN: %v", err)
	}

	e := newInstallEnv(t)
	rel := t.TempDir()
	writeFile(t, filepath.Join(rel, "rulesd"),
		"#!/bin/sh\necho '{\"api\":1,\"rulesd\":\"0.3.0\",\"mihomo\":\"\",\"installed\":false,\"role\":\"\"}'\n", 0o755)
	bin, err := os.ReadFile(real)
	if err != nil {
		t.Fatal(err)
	}
	writeFile(t, filepath.Join(rel, "mihomo"), string(bin), 0o755)

	if code, out := run(t, e.root, "install", "--role", "ingress", "--release-dir", rel, "--socks-port", "1080"); code != 0 {
		t.Fatalf("install failed: %s", out)
	}
	if code, out := run(t, e.root, "apply", "--json"); code != 0 {
		t.Fatalf("apply failed: %s", out)
	}
	if code, out := run(t, e.root, "status", "--json"); code != 0 {
		t.Fatalf("status failed: %s", out)
	}
}
